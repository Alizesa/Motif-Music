import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/online/lx/fixture/lx_fixture_wave.dart';
import 'package:motif/online/lx/lx_http_connection.dart';
import 'package:motif/online/lx/lx_request_error.dart';

void main() {
  final v4 = InternetAddress('8.8.8.8');
  final other = InternetAddress('1.1.1.1');
  final v6 = InternetAddress('2606:4700:4700::1111');
  final private = InternetAddress('192.168.0.1');
  late PcmCancellation owner;
  late List<InternetAddress> peers;
  late List<int> ports;
  late List<Completer<RawSocket>> sockets;
  late PcmCancellation dialScope;
  setUp(() {
    owner = PcmCancellation();
    peers = [];
    ports = [];
    sockets = [];
  });
  tearDown(() => expect(ports, everyElement(8443)));

  LxSocketBody reply(String text, [int chunk = 1024]) {
    final body = LxSocketBody(
      _Bytes(text, chunk),
      PcmCancellation(),
      () {},
      lxWireTimeout,
    );
    addTearDown(body.close);
    return body;
  }

  const hints = 'HTTP/1.1 103 Early Hints\r\nLink: <other>\r\n\r\n';
  const ok = 'HTTP/1.1 200 OK\r\nX_Trace: b\r\nContent-Length: 2\r\n\r\nok';
  for (final use in [LxWireUse.scriptApi, LxWireUse.scriptMedia]) {
    test(
      'script replies keep final headers and body after interim blocks for $use',
      () async {
        for (final chunk in [1, 17, 1024]) {
          final body = reply('HTTP/1.1 100 Continue\r\n\r\n$hints$ok', chunk);
          final finalBlock = await body.readHeaders(use);
          expect(finalBlock.status, 200);
          expect(finalBlock.reason, 'OK');
          expect(finalBlock.headers, {
            'content-length': ['2'],
            'x_trace': ['b'],
          });
          final payload = <int>[];
          while (payload.length < 2) {
            payload.addAll(await body.read(2 - payload.length));
          }
          expect(ascii.decode(payload), 'ok');
        }
        final http10 = reply('HTTP/1.0 403 Forbidden\r\n\r\n');
        expect((await http10.readHeaders(use)).status, 403);
      },
    );
  }

  test('interim headers cannot exceed shared limits, mask framing or switch protocols', () async {
    for (final invalid in [
      'HTTP/1.1 101 Switching Protocols\r\n\r\n$ok',
      'HTTP/1.1 100 Continue\r\nContent-Length: 0\r\n\r\n$ok',
      'HTTP/1.0 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n',
      'HTTP/1.1 200 OK\r\nBad Field: value\r\n\r\n',
      'HTTP/1.1 200 OK\r\nBad: value\n\r\n\r\n',
      '${hints * 5}$ok',
      'HTTP/1.1 103 Hints\r\n${'X: y\r\n' * 63}\r\n$ok',
      'HTTP/1.1 103 Hints\r\n${'X: ${"a" * 2040}\r\n' * 8}\r\n$ok',
    ]) {
      await expectLater(
        reply(invalid).readHeaders(LxWireUse.scriptApi),
        throwsA(isA<FixtureMediaException>()),
      );
    }
    for (final use in [LxWireUse.scriptDownload, LxWireUse.managedHttps]) {
      await expectLater(
        reply(ok).readHeaders(use),
        throwsA(isA<FixtureMediaException>()),
      );
      await expectLater(
        reply('HTTP/1.0 200 OK\r\n\r\n').readHeaders(use),
        throwsA(isA<FixtureMediaException>()),
      );
    }
  });

  Future<RawSocket> connect(
    List<InternetAddress> ips, [
    LxWireUse use = LxWireUse.scriptApi,
  ]) => connectLxPeer(
    ips,
    8443,
    owner,
    use: use,
    dial: (address, port, work) {
      ports.add(port);
      dialScope = work;
      peers.add(address);
      final socket = Completer<RawSocket>();
      sockets.add(socket);
      return socket.future;
    },
  );

  Matcher reason(LxRequestFailure why) =>
      throwsA(isA<LxRequestException>().having((e) => e.reason, 'reason', why));

  testWidgets(
    'an immediate TCP connection starts no other dial or lingering timer',
    (tester) async {
      final result = connect([v6, v4, private]);
      final socket = _Peer(v4);
      sockets.single.complete(socket);
      expect(await result, same(socket));
      await tester.pump(const Duration(seconds: 12));
      expect(peers, [v4]);
      expect(owner.cancelled, isFalse);
      expect(socket.closed, isFalse);
    },
  );

  for (final alternate in [v6, other]) {
    testWidgets(
      'a stalled address gives a checked ${alternate.type} peer a turn at 250ms',
      (tester) async {
        final result = connect([private, v4, v4, other, alternate]);
        await tester.pump(const Duration(milliseconds: 249));
        expect(peers, [v4]);
        await tester.pump(const Duration(milliseconds: 1));
        expect(peers, [v4, alternate]);
        final winner = _Peer(alternate);
        sockets.last.complete(winner);
        expect(await result, same(winner));
        expect(dialScope.cancelled, isTrue);
        final late = _Peer(v4);
        sockets.first.complete(late);
        await tester.pump();
        expect(late.closed, isTrue);
        expect(winner.closed, isFalse);
      },
    );
  }

  testWidgets(
    'immediate failure can use the second address without a timer tick',
    (tester) async {
      final result = connect([v4, other]);
      sockets.first.completeError(const SocketException('first'));
      await tester.pump();
      expect(peers, [v4, other]);
      final failed = expectLater(result, reason(LxRequestFailure.connect));
      sockets.last.completeError(const SocketException('second'));
      await failed;
      expect(owner.cancelled, isFalse);
    },
  );

  for (final use in [LxWireUse.scriptApi, LxWireUse.scriptMedia]) {
    testWidgets('both peers share the three-second TCP budget for $use', (
      tester,
    ) async {
      var stopped = false;
      final result = expectLater(
        connect([v4, v6, other], use),
        reason(LxRequestFailure.connect),
      ).whenComplete(() => stopped = true);
      await tester.pump(const Duration(milliseconds: 2999));
      expect(stopped, isFalse);
      expect(peers, [v4, v6]);
      await tester.pump(const Duration(milliseconds: 1));
      await result;
      expect(dialScope.cancelled, isTrue);
      expect(owner.cancelled, isFalse);
    });
  }

  testWidgets(
    'cancellation stops pending dials, never turns into a connect failure',
    (tester) async {
      final result = expectLater(
        connect([v4, v6]),
        throwsA(isA<PcmCancelled>()),
      );
      owner.cancel();
      await result;
      final late = _Peer(v4);
      sockets.single.complete(late);
      await tester.pump(const Duration(seconds: 5));
      expect(late.closed, isTrue);
      expect(peers, [v4]);
    },
  );

  testWidgets('unapproved DNS or a changed peer address or port is terminal', (
    tester,
  ) async {
    for (final ips in [
      [private],
      List.filled(33, v4),
    ]) {
      await expectLater(connect(ips), reason(LxRequestFailure.privateAddress));
    }
    expect(peers, isEmpty);
    for (final bad in [_Peer(private), _Peer(other), _Peer(v4, 443)]) {
      final rejected = expectLater(
        connect([v4, v6]),
        reason(LxRequestFailure.privateAddress),
      );
      sockets.last.complete(bad);
      await rejected;
      expect(bad.closed, isTrue);
    }
    expect(peers, [v4, v4, v4]);
  });

  for (final use in [LxWireUse.scriptDownload, LxWireUse.managedHttps]) {
    testWidgets('$use keeps its existing single peer and outer timeout', (
      tester,
    ) async {
      final result = connect([v4, v6], use);
      await tester.pump(const Duration(seconds: 4));
      expect(peers, [v4]);
      final socket = _Peer(v4);
      sockets.single.complete(socket);
      expect(await result, same(socket));
    });
  }
}

class _Bytes extends _Peer {
  _Bytes(String text, this.chunk)
    : remaining = ascii.encode(text),
      super(InternetAddress('8.8.8.8'));
  Uint8List remaining;
  final int chunk;
  @override
  Uint8List read([int? len]) {
    final size = (len ?? chunk).clamp(1, chunk).clamp(0, remaining.length);
    final data = Uint8List.sublistView(remaining, 0, size);
    remaining = Uint8List.sublistView(remaining, size);
    return data;
  }
}

class _Peer implements RawSocket {
  _Peer(this.remoteAddress, [this.remotePort = 8443]);
  @override
  final InternetAddress remoteAddress;
  @override
  final int remotePort;
  bool closed = false;
  @override
  Future<RawSocket> close() async {
    closed = true;
    return this;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
