// Reads a running service of the previous release, the one test/previous_service
// pins: readers move to this client before the service moves, so this client
// must read every answer that service gives.
@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_content_id/is_content_id.dart' show ObjectId;
import 'package:is_logbook_client/is_logbook_client.dart';
import 'package:is_logbook_format/is_logbook_format.dart' show Kind;
import 'package:is_shapes/is_shapes.dart' show TrajectoryId;
import 'package:test/test.dart';

Uint8List bytesOf(String s) => utf8.encode(s);

Kind kind(String name) => Kind.parse(name)!;

final servicePackage = Directory('test/previous_service').absolute.path;

void main() {
  final me = Process.runSync('id', ['-un']).stdout.toString().trim();
  late Directory dir;
  late Process service;
  late LogbookWriter writer;
  late LogbookReader reader;

  setUpAll(() async {
    final got = await Process.run(Platform.resolvedExecutable, [
      'pub',
      'get',
    ], workingDirectory: servicePackage);
    if (got.exitCode != 0) throw StateError('pub get: ${got.stderr}');
  });

  setUp(() async {
    // Unix socket paths are short (about 104 bytes on macOS).
    dir = Directory('/tmp').createTempSync('pc');
    File('${dir.path}/senders').writeAsStringSync(
      '$me turn witnessed users-assigned-to-trajectory reply-chunk\n'
      'attaching: reply-chunk\n',
    );
    service = await Process.start(
      Platform.resolvedExecutable,
      ['run', 'is_logbook:service'],
      workingDirectory: servicePackage,
      environment: {
        'LOGBOOK_DIR': '${dir.path}/j',
        'LOGBOOK_SOCKET': '${dir.path}/w.sock',
        'LOGBOOK_SENDERS': '${dir.path}/senders',
        'LOGBOOK_READ_SOCKET': '${dir.path}/r.sock',
      },
    );
    final err = StringBuffer();
    service.stderr.transform(utf8.decoder).listen(err.write);
    // The service prints its code hash once both sockets are listening.
    final started = await service.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .asBroadcastStream()
        .firstWhere((l) => l.startsWith('code '), orElse: () => '')
        .timeout(const Duration(seconds: 60));
    if (started.isEmpty) throw StateError('service did not start: $err');
    writer = LogbookWriter('${dir.path}/w.sock');
    reader = LogbookReader('${dir.path}/r.sock');
  });

  tearDown(() async {
    service.kill();
    await service.exitCode;
    dir.deleteSync(recursive: true);
  });

  Future<ObjectId> write(String k, String body, [ObjectId? previous]) async =>
      switch (await writer.write(kind(k), bytesOf(body), previous: previous)) {
        Written(:final entry) => entry,
        final other => throw StateError('$other'),
      };

  File objectOf(ObjectId id) => File(
    '${dir.path}/j/objects/${id.hex.substring(0, 2)}/${id.hex.substring(2)}',
  );

  test('the writer is answered as by the current service', () async {
    final a = await write('turn', 'a');
    expect(
      await writer.write(kind('turn'), bytesOf('a')),
      isA<AlreadyRecorded>().having((r) => r.entry, 'entry', a),
    );
    final b = await write('turn', 'b', a);
    expect(
      await writer.write(kind('turn'), bytesOf('c'), previous: a),
      isA<NotTip>().having((r) => r.tip, 'tip', b),
    );
    expect(
      await writer.write(kind('other'), bytesOf('x')),
      isA<WriteRefused>(),
    );
  });

  test('subscribes to every kind: backlog, caught-up, then live', () async {
    final a = await write('turn', 'a');
    final w = await write('witnessed', 'w', a);
    final items = StreamIterator(reader.subscribe());
    final seen = <Subscribed>[];
    while (await items.moveNext()) {
      seen.add(items.current);
      if (items.current is CaughtUp) break;
    }
    // The service's own `started` entry comes first.
    expect(seen.whereType<Entry>().map((e) => e.kind.toString()), [
      'started',
      'turn',
      'witnessed',
    ]);
    final entries = seen.whereType<Entry>().toList();
    expect(entries[1].id, a);
    expect(entries[2].previous, a);
    expect(utf8.decode(entries[2].body), 'w');
    expect((seen.last as CaughtUp).head, w);

    final live = await write('turn', 'live');
    expect(await items.moveNext(), isTrue);
    expect((items.current as Entry).id, live);
    await items.cancel();
  });

  test('subscribes to some kinds, from an entry', () async {
    final a = await write('turn', 'a');
    await write('witnessed', 'w');
    final b = await write('turn', 'b', a);
    final items = await reader
        .subscribe(kinds: {kind('turn')}, from: a)
        .take(2)
        .toList();
    expect((items[0] as Entry).id, b);
    expect((items[1] as CaughtUp).head, b);
  });

  test('is refused a subscription from an entry it does not hold', () async {
    await expectLater(
      reader.subscribe(from: ObjectId.of(bytesOf('nothing'))).toList(),
      throwsA(isA<ReadRefused>()),
    );
  });

  test("subscribing passes over an entry whose bytes are gone", () async {
    final a = await write('turn', 'a');
    final b = await write('turn', 'b', a);
    objectOf(a).deleteSync();
    final items = await reader
        .subscribe(kinds: {kind('turn')})
        .take(2)
        .toList();
    expect((items[0] as Entry).id, b);
    expect((items[1] as CaughtUp).head, b);
  });

  test("answers a chain's tip, refuses an unknown entry", () async {
    final a = await write('turn', 'a');
    final b = await write('turn', 'b', a);
    expect(await reader.tip(a), b);
    await expectLater(
      reader.tip(ObjectId.of(bytesOf('nothing'))),
      throwsA(isA<ReadRefused>()),
    );
  });

  test('gets an entry with its 96 bytes, checked', () async {
    final a = await write('turn', 'a');
    final b = await write('turn', 'b', a);
    final entry = (await reader.get(b) as GotEntry).entry;
    expect(entry.id, b);
    expect(entry.previous, a);
    expect(utf8.decode(entry.body), 'b');
  });

  test('says none for an entry the logbook does not hold', () async {
    expect(await reader.get(ObjectId.of(bytesOf('x'))), isA<GotNone>());
  });

  test('says unreadable when the bytes are missing or corrupt', () async {
    final a = await write('turn', 'a');
    final b = await write('turn', 'b', a);
    objectOf(a).deleteSync();
    objectOf(b).writeAsStringSync('not b');
    expect((await reader.get(a) as GotUnreadable).why, Unreadable.missing);
    expect((await reader.get(b) as GotUnreadable).why, Unreadable.corrupt);
  });

  test('says which trajectory owns each entry', () async {
    final trajectory = TrajectoryId.parse('a1' * 32)!;
    final a = await write(
      'users-assigned-to-trajectory',
      '{"trajectory":"${trajectory.hex}","mission":"${'b1' * 32}",'
          '"loopUser":"$me","suit":"9001"}',
    );
    final t = await write('turn', 't', a);
    final r = await write('reply-chunk', '$a\nchunk');
    final unowned = await write('turn', 'u');
    final expected = {
      a: trajectory,
      t: trajectory,
      r: trajectory,
      unowned: null,
    };
    final subscribed = await reader
        .subscribe(
          kinds: {
            Kind.usersAssignedToTrajectory,
            kind('turn'),
            kind('reply-chunk'),
          },
        )
        .takeWhile((s) => s is Entry)
        .cast<Entry>()
        .toList();
    expect({for (final e in subscribed) e.id: e.trajectory}, expected);
    for (final MapEntry(key: id, value: owner) in expected.entries) {
      final got = await reader.get(id);
      expect((got as GotEntry).entry.trajectory, owner, reason: id.hex);
    }
  });
}
