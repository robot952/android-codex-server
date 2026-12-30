import 'dart:async';
import 'dart:typed_data';

typedef ImageReadProgress = void Function(int receivedBytes, int totalBytes);
typedef RemoteImageCacheKey = ({
  String profileId,
  Object connection,
  String path,
  int maxBytes,
});

/// Encoded image bytes shared across Work pages for the lifetime of a host
/// connection. Recency is based on viewing, not download order.
class RemoteImageCache {
  RemoteImageCache({this.maxEntries = 20, this.maxBytes = 64 * 1024 * 1024})
    : assert(maxEntries > 0),
      assert(maxBytes > 0);

  final int maxEntries;
  final int maxBytes;
  final _images = <RemoteImageCacheKey, _CachedImage>{};
  final _pending = <RemoteImageCacheKey, _ImageRead>{};
  int _byteCount = 0;

  Future<Uint8List> read(
    RemoteImageCacheKey key, {
    required Future<Uint8List> Function(ImageReadProgress progress) load,
    String? revision = 'unversioned',
    ImageReadProgress? onProgress,
    bool forceReload = false,
  }) {
    final cached = _images.remove(key);
    if (cached != null) {
      if (!forceReload && revision != null && cached.revision == revision) {
        _images[key] = cached;
        onProgress?.call(cached.bytes.length, cached.bytes.length);
        return Future.value(cached.bytes);
      }
      _byteCount -= cached.bytes.length;
    }
    final pending = _pending[key];
    if (!forceReload && pending != null && pending.revision == revision) {
      pending.listen(onProgress);
      return pending.result;
    }

    final request = _ImageRead(revision)..listen(onProgress);
    _pending[key] = request;
    request.result = Future.sync(() => load(request.report))
        .then((bytes) {
          if (bytes.isEmpty || bytes.length > key.maxBytes) {
            throw StateError('图片大小无效或超过预览限制');
          }
          // Retain one stable, immutable buffer so Flutter can also reuse its
          // decoded MemoryImage when the same preview is opened again.
          final image = Uint8List.fromList(bytes).asUnmodifiableView();
          if (identical(_pending[key], request) &&
              revision != null &&
              image.length <= maxBytes) {
            _images[key] = _CachedImage(image, revision);
            _byteCount += image.length;
            while (_images.length > maxEntries || _byteCount > maxBytes) {
              _byteCount -= _images.remove(_images.keys.first)!.bytes.length;
            }
          }
          return image;
        })
        .whenComplete(() {
          if (identical(_pending[key], request)) _pending.remove(key);
          request.listeners.clear();
        });
    return request.result;
  }

  void clearProfile(String profileId) {
    _images.removeWhere((key, cached) {
      if (key.profileId != profileId) return false;
      _byteCount -= cached.bytes.length;
      return true;
    });
    _pending.removeWhere((key, request) {
      if (key.profileId != profileId) return false;
      request.listeners.clear();
      return true;
    });
  }

  void clear() {
    _images.clear();
    _byteCount = 0;
    for (final request in _pending.values) {
      request.listeners.clear();
    }
    _pending.clear();
  }
}

class _CachedImage {
  const _CachedImage(this.bytes, this.revision);

  final Uint8List bytes;
  final String revision;
}

class _ImageRead {
  _ImageRead(this.revision);

  final String? revision;
  late final Future<Uint8List> result;
  final listeners = <ImageReadProgress>[];
  (int, int)? progress;

  void listen(ImageReadProgress? listener) {
    if (listener == null) return;
    listeners.add(listener);
    final latest = progress;
    if (latest != null) listener(latest.$1, latest.$2);
  }

  void report(int receivedBytes, int totalBytes) {
    progress = (receivedBytes, totalBytes);
    for (final listener in List<ImageReadProgress>.of(listeners)) {
      listener(receivedBytes, totalBytes);
    }
  }
}
