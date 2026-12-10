import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';
import 'dart:ui' show Rect;

import 'package:web/web.dart' as web;

/// Inline JavaScript source for the image processing Web Worker.
///
/// Receives a transferred ImageBitmap, draws it onto an OffscreenCanvas at the
/// requested size, paints mask rectangles, encodes to JPEG via convertToBlob,
/// and transfers the result back as an ArrayBuffer (zero-copy).
const String _workerScript = '''
self.onmessage = async function(e) {
  // DIAG: track which step throws so CI logs show more than "Type error".
  let step = 'destructure';
  let info = '';
  try {
    const { imageBitmap, width, height, jpegQuality, maskRects } = e.data;
    info = 'bitmap=' + Object.prototype.toString.call(imageBitmap) +
      ' ' + (imageBitmap && imageBitmap.width) + 'x' + (imageBitmap && imageBitmap.height) +
      ' size=' + width + 'x' + height + ' q=' + jpegQuality +
      ' maskRects=' + Object.prototype.toString.call(maskRects);
    step = 'new OffscreenCanvas';
    const canvas = new OffscreenCanvas(width, height);
    step = 'getContext';
    const ctx = canvas.getContext('2d');
    info += ' ctx=' + Object.prototype.toString.call(ctx);
    step = 'drawImage';
    ctx.drawImage(imageBitmap, 0, 0, width, height);
    step = 'close';
    imageBitmap.close();
    step = 'fillRect';

    ctx.fillStyle = '#cccccc';
    for (let i = 0; i < maskRects.length; i += 4) {
      // Snapped outward to whole pixels: a fractional rect anti-aliases its
      // edge, leaving the boundary pixels a blend of mask and content.
      const left = Math.floor(maskRects[i]);
      const top = Math.floor(maskRects[i + 1]);
      const right = Math.ceil(maskRects[i] + maskRects[i + 2]);
      const bottom = Math.ceil(maskRects[i + 1] + maskRects[i + 3]);
      ctx.fillRect(left, top, right - left, bottom - top);
    }

    step = 'convertToBlob';
    const blob = await canvas.convertToBlob({
      type: 'image/jpeg',
      quality: jpegQuality
    });
    info += ' blob=' + blob.type + '/' + blob.size;
    step = 'arrayBuffer';
    const jpegBuffer = await blob.arrayBuffer();
    step = 'postMessage';
    self.postMessage({ jpegBuffer: jpegBuffer }, [jpegBuffer]);
  } catch (err) {
    self.postMessage({ error: (err && err.name) + ' at step "' + step + '": ' +
      ((err && err.message) || String(err)) + ' [' + info + '] stack: ' +
      (err && err.stack) });
  }
};
''';

/// Extension type for the worker's response message data.
extension type _WorkerResponse._(JSObject _) implements JSObject {
  external JSArrayBuffer? get jpegBuffer;
  external JSString? get error;
}

/// Message payload for a GPU/browser-backed surface snapshot.
extension type _WorkerBitmapMessage._(JSObject _) implements JSObject {
  external factory _WorkerBitmapMessage({
    web.ImageBitmap imageBitmap,
    JSNumber width,
    JSNumber height,
    JSNumber jpegQuality,
    JSArray<JSNumber> maskRects,
  });
}

/// Manages a Web Worker for off-main-thread image compression.
///
/// Created once and reused for all captures. The worker paints privacy masks
/// and encodes surface snapshots using browser-native OffscreenCanvas and
/// convertToBlob APIs.
class WebImageWorker {
  final web.Worker _worker;
  final String _blobUrl;
  Completer<Uint8List>? _pending;
  bool _disposed = false;

  WebImageWorker._(this._worker, this._blobUrl) {
    _worker.onmessage = _onMessage.toJS;
    _worker.onerror = _onError.toJS;
    _worker.addEventListener('messageerror', _onError.toJS);
  }

  /// Creates a new Web Worker from an inline Blob URL.
  ///
  /// Returns `null` if worker creation fails (e.g., CSP blocks Blob URLs).
  static WebImageWorker? create() {
    try {
      final blob = web.Blob(
        [_workerScript.toJS].toJS,
        web.BlobPropertyBag(type: 'text/javascript'),
      );
      final blobUrl = web.URL.createObjectURL(blob);
      final web.Worker worker;
      try {
        worker = web.Worker(blobUrl.toJS);
      } catch (_) {
        // A CSP that blocks blob: workers throws here; do not leak the URL.
        web.URL.revokeObjectURL(blobUrl);
        return null;
      }
      return WebImageWorker._(worker, blobUrl);
    } catch (_) {
      return null;
    }
  }

  /// Scales, masks, and encodes a transferable browser surface snapshot.
  ///
  /// Ownership of [imageBitmap] is transferred to the worker. This avoids a
  /// synchronous GPU readback and avoids copying RGBA through Dart/Wasm.
  Future<Uint8List> processImageBitmap({
    required web.ImageBitmap imageBitmap,
    required int width,
    required int height,
    required double jpegQuality,
    required List<Rect> maskRects,
  }) {
    if (_disposed) {
      imageBitmap.close();
      return Future.error(StateError('WebImageWorker is disposed'));
    }
    if (_pending != null) {
      imageBitmap.close();
      return Future.error(StateError('Worker is already processing an image'));
    }

    final jsMaskRects = _maskRectsToJs(maskRects);
    final message = _WorkerBitmapMessage(
      imageBitmap: imageBitmap,
      width: width.toJS,
      height: height.toJS,
      jpegQuality: jpegQuality.toJS,
      maskRects: jsMaskRects,
    );
    final completer = Completer<Uint8List>();
    _pending = completer;
    try {
      // DIAG: clone instead of transfer to test whether Safari 27.2 on
      // macOS 26 drops transferred ImageBitmaps (arrives as null).
      _worker.postMessage(message);
      imageBitmap.close();
    } catch (error, stackTrace) {
      _pending = null;
      imageBitmap.close();
      completer.completeError(error, stackTrace);
    }
    return completer.future;
  }

  static JSArray<JSNumber> _maskRectsToJs(List<Rect> maskRects) => <JSNumber>[
    for (final rect in maskRects) ...<JSNumber>[
      rect.left.toJS,
      rect.top.toJS,
      rect.width.toJS,
      rect.height.toJS,
    ],
  ].toJS;

  void _onMessage(web.MessageEvent event) {
    final completer = _pending;
    if (completer == null) return;
    _pending = null;

    final response = event.data as _WorkerResponse;

    final error = response.error;
    if (error != null) {
      completer.completeError(Exception('Worker error: ${error.toDart}'));
      return;
    }

    final jpegBuffer = response.jpegBuffer;
    if (jpegBuffer == null) {
      completer.completeError(Exception('Worker returned no data'));
      return;
    }

    completer.complete(jpegBuffer.toDart.asUint8List());
  }

  void _onError(web.Event event) {
    event.preventDefault();
    final completer = _pending;
    if (completer == null) return;
    _pending = null;
    completer.completeError(Exception('Worker ${event.type}'));
  }

  /// Terminates the worker and revokes the Blob URL.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _worker.terminate();
    web.URL.revokeObjectURL(_blobUrl);

    final completer = _pending;
    if (completer != null) {
      _pending = null;
      completer.completeError(StateError('Worker disposed during processing'));
    }
  }
}
