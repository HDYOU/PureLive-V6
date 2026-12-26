import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:astra_adapters/astra_adapters.dart';
import 'package:flutter_test/flutter_test.dart';

/// An edge that, like SOOP's and YY's chat servers, answers only a handshake
/// whose field names are spelled as a browser spells them.
Future<ServerSocket> _edge(void Function(String head) seen) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((socket) {
    final buffer = BytesBuilder();
    var answered = false;
    socket.listen((data) {
      if (answered) return;
      buffer.add(data);
      final head = latin1.decode(buffer.toBytes());
      final end = head.indexOf('\r\n\r\n');
      if (end < 0) return;
      answered = true;
      seen(head.substring(0, end));
      final key = RegExp(r'^Sec-WebSocket-Key: (.*)$', multiLine: true).firstMatch(head);
      if (key == null ||
          !head.contains('Connection: Upgrade') ||
          !head.contains('Upgrade: websocket')) {
        socket.destroy();
        return;
      }
      socket.add(
        utf8.encode(
          'HTTP/1.1 101 Switching Protocols\r\n'
          'Connection: Upgrade\r\nUpgrade: websocket\r\n'
          'Sec-WebSocket-Accept: ${ExactDuplex.acceptKey(key.group(1)!)}\r\n'
          'Sec-WebSocket-Protocol: chat\r\n\r\n',
        ),
      );
      // One unmasked text frame from the edge.
      socket.add([0x81, 0x02, ...utf8.encode('ok')]);
    });
  });
  return server;
}

void main() {
  test('the handshake keeps the caller spelling dart:io would lower-case', () {
    final request = ExactDuplex.handshake(
      Uri.parse('wss://chat.example.com:8001/Websocket/room'),
      nonce: 'dGhlIHNhbXBsZSBub25jZQ==',
      protocols: const ['chat'],
      headers: const {'User-Agent': 'Chrome/146', 'Sec-WebSocket-Key': 'dropped'},
    );
    expect(
      request,
      startsWith(
        'GET /Websocket/room HTTP/1.1\r\nHost: chat.example.com:8001\r\n'
        'User-Agent: Chrome/146\r\n',
      ),
    );
    expect(request, contains('\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n'));
    expect(request, contains('\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n'));
    expect(request, contains('\r\nSec-WebSocket-Version: 13\r\n'));
    expect(request, contains('\r\nSec-WebSocket-Protocol: chat\r\n'));
    expect('Sec-WebSocket-Key: dropped', isNot(contains(request)));
    expect(ExactDuplex.acceptKey('dGhlIHNhbXBsZSBub25jZQ=='), 's3pPLMBiTxaQ9kYGzzhZRbK+xOo=');
  });

  test('an upgrade carries text and binary messages both ways', () async {
    late String head;
    final server = await _edge((value) => head = value);
    final wire = await ExactDuplex.connect(
      Uri(scheme: 'ws', host: '127.0.0.1', port: server.port, path: '/Websocket/room'),
      headers: const {'User-Agent': 'Chrome/146'},
      protocols: const ['chat'],
    );
    expect(head, contains('\r\nConnection: Upgrade'));
    final first = await wire.messages.first;
    expect(first, 'ok');
    expect(wire.protocol, 'chat');
    await wire.close();
    await server.close();
  });

  test('an edge that stays silent fails the connect, not the room', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) => socket.listen((_) {}));
    await expectLater(
      ExactDuplex.connect(
        Uri(scheme: 'ws', host: '127.0.0.1', port: server.port, path: '/x'),
        timeout: const Duration(milliseconds: 300),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await server.close();
  });
}
