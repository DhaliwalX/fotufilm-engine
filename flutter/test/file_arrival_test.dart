// A file on a slow disk read ahead of the engine, and the part of it that has come.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/file_arrival_io.dart';

const _mega = 1 << 20;

/// A file of `megabytes` whose pieces each take `piece` to come, the first one `first`.
class _Disk implements File, RandomAccessFile {
  _Disk(this.megabytes, {this.first = Duration.zero, this.piece = Duration.zero});
  final int megabytes;
  final Duration first, piece;
  int come = 0;
  bool closed = false;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async => this;
  @override
  Future<int> length() async => megabytes * _mega;
  @override
  Future<int> readInto(List<int> buffer, [int start = 0, int? end]) async {
    await Future<void>.delayed(come == 0 ? first : piece);
    if (come == megabytes * _mega) return 0;
    come += _mega;
    return _mega;
  }

  @override
  Future<void> close() async => closed = true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  /// Brings `disk` in, and answers the parts that were said and what closes it.
  Future<(List<double?>, Future<void> Function()?)> bring(_Disk disk,
      {bool whole = true, bool Function()? cancelled, Future<double?> Function()? downloaded}) async {
    final parts = <double?>[];
    final close = await IOOverrides.runZoned(
        () => bringIn('/cloud/a.nef',
            whole: whole,
            onPart: parts.add,
            cancelled: cancelled ?? () => false,
            downloaded: (_) async => await downloaded?.call()),
        createFile: (_) => disk);
    return (parts, close);
  }

  test('a slow file says how much of it has come, and stays open for the engine', () async {
    final disk = _Disk(10, piece: const Duration(milliseconds: 100));
    final (parts, close) = await bring(disk);
    expect(parts.last, isNull, reason: 'what is left is the engine opening it');
    final said = parts.whereType<double>().toList();
    expect(said, isNotEmpty);
    expect(said, [...said]..sort());
    expect(said.first, greaterThan(.3), reason: 'nothing is said at once');
    expect(said.last, 1);
    expect(disk.closed, isFalse);
    await close!();
    expect(disk.closed, isTrue);
  });

  test('a quick disk is left to the engine after a few pieces', () async {
    final disk = _Disk(60);
    final (parts, _) = await bring(disk);
    expect(disk.come, 4 * _mega);
    expect(parts, [null]);
  });

  test('a file still in the cloud says how much is downloaded', () async {
    var asked = 0;
    final disk = _Disk(3, first: const Duration(milliseconds: 1700));
    final (parts, _) = await bring(disk, downloaded: () async => [.2, .6, null][asked++]);
    expect(parts, [.2, .6, .6, .67, 1, null].map((p) => p == null ? null : closeTo(p, .01)));
  });

  test('a movie is read no further than its download needs', () async {
    final disk = _Disk(500);
    await bring(disk, whole: false);
    expect(disk.come, _mega);
  });

  test('Cancel stops the reading', () async {
    final disk = _Disk(100, piece: const Duration(milliseconds: 20));
    await bring(disk, cancelled: () => disk.come >= 8 * _mega);
    expect(disk.come, 8 * _mega);
  });

  test('a file that cannot be read is left to the engine', () async {
    final close = await bringIn('${Directory.systemTemp.path}/not-there.nef',
        whole: true,
        onPart: (part) => expect(part, isNull),
        cancelled: () => false,
        downloaded: (_) async => null);
    expect(close, isNull);
  });
}
