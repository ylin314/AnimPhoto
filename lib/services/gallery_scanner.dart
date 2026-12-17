/// 系统相册动态照片扫描服务。
///
/// 负责权限、MediaStore 枚举、扫描缓存和单文件识别；
/// 页面只维护展示状态与扫描任务串行化。
library;

import 'dart:io';
import 'dart:math' as math;

import '../core/brand.dart';
import '../core/motion_photo.dart';
import '../core/motion_photo_parser.dart';
import '../models/live_photo_entry.dart';
import '../platform/media_scan.dart';
import '../utils/log.dart';
import '../utils/scan_cache.dart';

class GalleryScanProgress {
  const GalleryScanProgress({
    required this.scanned,
    required this.total,
    required this.found,
  });

  final int scanned;
  final int total;
  final int found;
}

class GalleryScanResult {
  const GalleryScanResult({
    required this.deviceBrand,
    required this.entries,
    required this.cacheHits,
  });

  final DeviceBrand deviceBrand;
  final List<LivePhotoEntry> entries;
  final int cacheHits;
}

class GalleryScanner {
  GalleryScanner._();

  static Future<GalleryScanResult> scan({
    required bool force,
    void Function(GalleryScanProgress progress)? onProgress,
    void Function(GalleryScanResult result)? onCached,
    void Function()? onRestricted,
  }) async {
    final elapsed = Stopwatch()..start();
    final rawBrand = await MediaScanService.getDeviceBrand();
    final deviceBrand = BrandDetector.fromManufacturer(rawBrand);
    if (!await MediaScanService.hasMediaPermission()) {
      onRestricted?.call();
      await MediaScanService.requestMediaPermissions();
      if (!await MediaScanService.hasMediaPermission()) {
        throw StateError('未授予相册读取权限，请在系统设置中授权后重试');
      }
    }
    final state = await MediaScanService.galleryState();
    // 部分授权的可见集可在代次不变时改变，不得先显示上次授权的相册。
    if (!state.full) onRestricted?.call();
    final snapshot = !force && state.full ? await GallerySnapshot.load() : null;
    if (snapshot != null) {
      final cached = GalleryScanResult(
        deviceBrand: deviceBrand,
        entries: snapshot.entries,
        cacheHits: snapshot.total,
      );
      if (state.revision != null && state.revision == snapshot.revision) {
        log('图库未变化，直接复用首页：${elapsed.elapsedMilliseconds} ms');
        return cached;
      }
      onCached?.call(cached);
    }

    // 变更时重新核对轻量元数据，包括已删除、移出相册的条目。不为命中项打开原图。
    final indexFuture = force
        ? Future.value(<String, ScanCacheEntry>{})
        : ScanCache.load();
    final items = await MediaScanService.scanImages();
    final cache = await indexFuture;
    final listed = elapsed.elapsedMilliseconds;
    final next = <String, ScanCacheEntry>{};
    final results = List<LivePhotoEntry?>.filled(items.length, null);
    var cursor = 0;
    var done = 0;
    var hits = 0;
    var found = 0;
    var errors = 0;
    var lastProgress = -100;
    void progress() {
      final now = elapsed.elapsedMilliseconds;
      if (done < items.length && now - lastProgress < 100) return;
      lastProgress = now;
      onProgress?.call(
        GalleryScanProgress(scanned: done, total: items.length, found: found),
      );
    }

    Future<void> worker() async {
      while (cursor < items.length) {
        final i = cursor++;
        final media = items[i];
        final key = media.cacheKey;
        var entry = cache[key];
        if (entry != null &&
            (entry.size != media.size ||
                entry.modified != media.modified ||
                (entry.id != null && entry.id != media.id) ||
                (entry.generation != null &&
                    entry.generation != media.generation) ||
                (media.generation == 0 && media.modified == 0))) {
          entry = null;
        }
        // 受限媒体副本可被系统清理。只核对实际会展示的副本。
        final savedPath = entry?.info?.path;
        if (savedPath != null &&
            savedPath != media.path &&
            !await File(savedPath).exists()) {
          entry = null;
        }
        if (entry == null) {
          try {
            final info = await _detect(media, force);
            entry = ScanCacheEntry(
              size: media.size,
              modified: media.modified,
              id: media.id,
              generation: media.generation,
              info: info.isLivePhoto ? info : null,
            );
          } catch (error) {
            // 短暂的云端/授权失败不能被永久记成普通照片。
            if (++errors == 1) log('读取媒体失败，将在下次重试：$error');
          }
        } else {
          hits++;
        }
        if (entry != null) {
          next[key] = entry;
          final info = entry.info;
          if (info != null) {
            results[i] = LivePhotoEntry(
              media: media.withPath(info.path),
              info: info,
            );
            found++;
          }
        }
        done++;
        progress();
      }
    }

    progress();
    // 固定数量的读取任务，结果按系统原始排序，避免创建与照片数量相同的 Future。
    await Future.wait(
      List.generate(math.min(4, items.length), (_) => worker()),
    );
    final entries = results.whereType<LivePhotoEntry>().toList();
    final current = await MediaScanService.galleryState();
    if (!current.full && state.full) {
      onRestricted?.call();
      throw StateError('相册授权已变化，请重新刷新');
    }
    final dirty = force || hits != items.length || cache.length != next.length;
    if (dirty) await ScanCache.save(next);
    try {
      if (current.full) {
        final stable = state.revision == current.revision && errors == 0;
        final revision = stable ? current.revision : null;
        if (dirty ||
            snapshot == null ||
            snapshot.revision != revision ||
            revision == null) {
          await GallerySnapshot(revision, items.length, entries).save();
        }
      } else {
        await GallerySnapshot.invalidate();
      }
    } catch (error) {
      log('保存首页缓存失败：$error');
    }
    log(
      '扫描完成：共 ${items.length}，缓存 $hits，动态 $found，失败 $errors，枚举 $listed ms，总计 ${elapsed.elapsedMilliseconds} ms',
    );
    return GalleryScanResult(
      deviceBrand: deviceBrand,
      entries: entries,
      cacheHits: hits,
    );
  }

  static Future<MotionPhotoInfo> _detect(MediaItem media, bool force) async {
    if (media.path.isNotEmpty) {
      try {
        return await MotionPhotoParser.detectFile(media.path);
      } on FileSystemException {
        // 部分系统返回了 DATA 但不允许直接打开，按 MediaStore ID 兜底。
      }
    }
    final local = await MediaScanService.materializeImage(media, force: force);
    return MotionPhotoParser.detectFile(local);
  }
}
