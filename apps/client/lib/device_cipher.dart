import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:astra_contracts/astra_contracts.dart';
import 'package:cryptography/cryptography.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';

/// One versioned record per purpose. Reading never creates a replacement key.
final class DeviceCipher implements SecretBoxStore {
  DeviceCipher(this.root);
  final Directory root;
  static const _channel = MethodChannel('astra/vault');
  static const _failure = Failure(Problem.unavailable,'本机密钥不可用，请重新连接账号或重新填写密码');
  static const maxSize = 1024 * 1024;
  /// Envelope kinds. Android prefers the platform keystore and falls back to an
  /// application-private key file when that channel cannot be used at all, so
  /// saving a login never depends on a single mechanism. Records already written
  /// keep their own kind and are read back through it.
  static const _keystore = 1, _local = 5;
  /// Why the keystore channel was skipped, kept to name the root cause if the
  /// fallback fails as well.
  static Object? _keystoreFault;
  int get _format => Platform.isAndroid ? _keystore : Platform.isIOS || Platform.isMacOS ? 2 :
      Platform.isWindows ? 3 : Platform.isLinux ? 4 : 0;

  /// The platform store names its refusal; keep that name, it is the only clue
  /// left once the encrypted row cannot be produced or opened.
  static String _detail(Object error) {
    final text = error is PlatformException
        ? [error.code,error.message].whereType<String>().where((s) => s.isNotEmpty).join(': ')
        : error.toString();
    final trimmed = text.trim();
    if (trimmed.isEmpty) return '未知原因';
    return trimmed.length > 160 ? trimmed.substring(0,160) : trimmed;
  }

  static Failure _reasoned(Object error) {
    if (error is Failure) return error;
    return Failure(Problem.unavailable,
        '本机密钥不可用（' + _detail(error) + '），请重新连接账号或重新填写密码');
  }

  /// Scrubbing is best effort. A buffer handed over by the platform channel is
  /// a read-only view, and failing to wipe it must never fail a save.
  static void _wipe(List<int>? data) {
    if (data == null) return;
    try {
      data.fillRange(0,data.length,0);
    } catch (_) {}
  }

  static Uint8List _binding(String purpose) =>
      Uint8List.fromList(utf8.encode('PureLive/Astra/1/' + purpose));

  static Uint8List _envelope(int kind,Uint8List sealed) =>
      Uint8List.fromList([0x41,0x53,1,kind,...sealed]);

  @override
  Future<Uint8List> seal(String purpose,String value) async {
    final plain = Uint8List.fromList(utf8.encode(value));
    if (plain.length > maxSize) throw _failure;
    _keystoreFault = null;
    try {
      if (Platform.isAndroid) {
        try {
          return _envelope(_keystore,await _platformTransform(purpose,plain,true));
        } on PlatformException catch (e) {
          _keystoreFault = e;
        } on MissingPluginException catch (e) {
          _keystoreFault = e;
        } on UnsupportedError catch (e) {
          _keystoreFault = e;
        }
        return _envelope(_local,await _localTransform(purpose,plain,true));
      }
      return _envelope(_format,await _transform(purpose,plain,true));
    } catch (e) {
      final fault = _keystoreFault;
      _keystoreFault = null;
      // The keystore already refused, so its reason explains the failure better
      // than whatever the fallback tripped over.
      throw _reasoned(fault ?? e);
    } finally {
      _wipe(plain);
    }
  }

  @override
  Future<String> open(String purpose,Uint8List bytes) async {
    if (bytes.length < 5 || bytes.length > maxSize+65536 || bytes[0] != 0x41 ||
        bytes[1] != 0x53 || bytes[2] != 1) throw _failure;
    final kind = bytes[3];
    final input = Uint8List.sublistView(bytes,4);
    try {
      final Uint8List data;
      if (kind == _keystore || kind == 2) {
        data = await _platformTransform(purpose,input,false);
      } else if (kind == _local) {
        data = await _localTransform(purpose,input,false);
      } else if (kind == 3 && Platform.isWindows) {
        data = _dpapi(false,input,_binding(purpose));
      } else if (kind == 4 && Platform.isLinux) {
        data = await _linuxTransform(purpose,input,false);
      } else {
        throw _failure;
      }
      try {
        return utf8.decode(data);
      } finally {
        _wipe(data);
      }
    } catch (e) {
      throw _reasoned(e);
    }
  }

  Future<Uint8List> _transform(String purpose,Uint8List input,bool seal) async {
    if (purpose.isEmpty || purpose.length > 512 || _format == 0) throw _failure;
    if (Platform.isWindows) return _dpapi(seal,input,_binding(purpose));
    if (Platform.isLinux) return _linuxTransform(purpose,input,seal);
    return _platformTransform(purpose,input,seal);
  }

  Future<Uint8List> _platformTransform(String purpose,Uint8List input,bool seal) async {
    if (purpose.isEmpty || purpose.length > 512) throw _failure;
    final result = await _channel.invokeMethod<Uint8List>(seal ? 'seal' : 'open',
      {'binding':_binding(purpose),'data':input});
    if (result == null) throw _failure;
    // Flutter may expose the platform reply as a read-only view. Wipe only
    // owned plaintext in open(), never mutate the engine's message buffer.
    return seal ? result : Uint8List.fromList(result);
  }

  Future<Uint8List> _linuxTransform(String purpose,Uint8List input,bool seal) async {
    final binding = _binding(purpose);
    final key = await _linuxKey(create:seal);
    final cipher = AesGcm.with256bits();
    if (seal) {
      final box = await cipher.encrypt(input,secretKey:key,aad:binding);
      return Uint8List.fromList(box.concatenation());
    }
    final box = SecretBox.fromConcatenation(input,nonceLength:12,macLength:16);
    return Uint8List.fromList(await cipher.decrypt(box,secretKey:key,aad:binding));
  }

  /// Fallback for an unusable platform keystore. The key lives inside the
  /// application's private directory, which the platform already isolates from
  /// other applications.
  Future<Uint8List> _localTransform(String purpose,Uint8List input,bool seal) async {
    final binding = _binding(purpose);
    final key = await _fileKey(create:seal);
    final cipher = AesGcm.with256bits();
    if (seal) {
      final box = await cipher.encrypt(input,secretKey:key,aad:binding);
      return Uint8List.fromList(box.concatenation());
    }
    final box = SecretBox.fromConcatenation(input,nonceLength:12,macLength:16);
    return Uint8List.fromList(await cipher.decrypt(box,secretKey:key,aad:binding));
  }

  Future<SecretKey> _fileKey({required bool create}) async {
    final path = File(root.path + '/.device-key-soft-v1');
    if (create && !await path.exists()) {
      await root.create(recursive:true);
      final random = Random.secure();
      final fresh = List<int>.generate(32,(_) => random.nextInt(256));
      final staging = File(path.path + '.new');
      try {
        await staging.writeAsBytes(fresh,flush:true);
        await staging.rename(path.path);
      } on FileSystemException {
        // A concurrent writer already published a key; reuse that one.
      } finally {
        if (await staging.exists()) await staging.delete();
      }
    }
    final stat = await path.stat();
    if (stat.size != 32) throw const Failure(Problem.unavailable,'本机密钥文件不可用');
    final bytes = await path.readAsBytes();
    if (bytes.length != 32) throw const Failure(Problem.unavailable,'本机密钥文件不可用');
    return SecretKey(bytes);
  }

  Future<SecretKey> _linuxKey({required bool create}) async {
    final path = File(root.path + '/.device-key-v1');
    if (!await path.exists() && create) {
      final temp = await root.createTemp('.vault-');
      final key = File(temp.path + '/key');
      try {
        final rng = Random.secure();
        await key.writeAsBytes(List<int>.generate(32,(_) => rng.nextInt(256)),flush:true);
        final chmod = await Process.run('/bin/chmod',['600',key.path]);
        if (chmod.exitCode != 0) throw _failure;
        // link fails on an existing name, including a concurrently created key.
        final link = await Process.run('/bin/ln',['--',key.path,path.path]);
        if (link.exitCode != 0 && !await path.exists()) throw _failure;
      } finally {
        if (await key.exists()) await key.delete();
        await temp.delete();
      }
    }
    if (await FileSystemEntity.type(path.path,followLinks:false) != FileSystemEntityType.file) throw _failure;
    final stat = await path.stat();
    if ((stat.mode & 63) != 0 || stat.size != 32) throw _failure;
    final bytes = await path.readAsBytes();
    if (bytes.length != 32) throw _failure;
    return SecretKey(bytes);
  }
}

final class _Bytes extends Struct {
  @Uint32()
  external int length;
  external Pointer<Uint8> address;
}

typedef _Crypt = Int32 Function(Pointer<_Bytes>,Pointer<Void>,Pointer<_Bytes>,Pointer<Void>,Pointer<Void>,Uint32,Pointer<_Bytes>);
typedef _Wrap = int Function(Pointer<_Bytes>,Pointer<Void>,Pointer<_Bytes>,Pointer<Void>,Pointer<Void>,int,Pointer<_Bytes>);

Uint8List _dpapi(bool seal,Uint8List data,Uint8List binding) {
  final dll = DynamicLibrary.open('crypt32.dll');
  final operation = dll.lookupFunction<_Crypt,_Wrap>(seal ? 'CryptProtectData' : 'CryptUnprotectData');
  final release = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<Pointer<Void> Function(Pointer<Void>),Pointer<Void> Function(Pointer<Void>)>('LocalFree');
  return using((arena) {
    Pointer<_Bytes> blob(Uint8List b) {
      final handle = arena<_Bytes>();
      final buf = arena<Uint8>(max(1,b.length));
      buf.asTypedList(b.length).setAll(0,b);
      handle.ref.length = b.length;
      handle.ref.address = buf;
      return handle;
    }
    final source = blob(data),extra = blob(binding),result = arena<_Bytes>();
    result.ref.address = nullptr;
    result.ref.length = 0;
    try {
      if (operation(source,nullptr,extra,nullptr,nullptr,1,result) == 0 ||
          result.ref.length > DeviceCipher.maxSize + 65536) throw DeviceCipher._failure;
      if (result.ref.length == 0) return Uint8List(0);
      return Uint8List.fromList(result.ref.address.asTypedList(result.ref.length));
    } finally {
      DeviceCipher._wipe(source.ref.address.asTypedList(max(1,data.length)));
      if (result.ref.address != nullptr) {
        if (!seal) DeviceCipher._wipe(result.ref.address.asTypedList(max(1,result.ref.length)));
        release(result.ref.address.cast());
      }
    }
  });
}
