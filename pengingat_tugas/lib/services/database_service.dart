import 'dart:convert';
import 'dart:math';
import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart' as SP;
import '../models/task_model.dart';
import '../models/user_model.dart';

class DatabaseService {
  static const String _usersBoxName = 'users';
  static const String _hiveKeyPrefsKey = 'hive_encryption_key';
  static Box<UserModel>? _usersBox;
  static Box<TaskModel>? _tasksBox;

  // PBKDF2-HMAC-SHA256 settings: 100k iterations, 16-byte salt, 32-byte derived key
  static const int _pbkdf2Iterations = 100000;
  static const int _saltLength = 16;
  static const int _derivedKeyLength = 32;

  /// Kunci enkripsi Hive (32 byte), disimpan di Flutter Secure Storage.
  static List<int>? _encryptionKey;

  static final FlutterSecureStorage _secureStorage = const FlutterSecureStorage();

  static Future<List<int>> _loadOrCreateEncryptionKey() async {
    // Coba muat dari Secure Storage terlebih dahulu
    final stored = await _secureStorage.read(key: _hiveKeyPrefsKey);
    if (stored != null) {
      return base64.decode(stored);
    }

    // Fallback: migrasi dari SharedPreferences (jika masih ada di versi lama)
    final prefs = await SP.SharedPreferences.getInstance();
    final storedSP = prefs.getString(_hiveKeyPrefsKey);
    if (storedSP != null) {
      await _secureStorage.write(key: _hiveKeyPrefsKey, value: storedSP);
      await prefs.remove(_hiveKeyPrefsKey);
      return base64.decode(storedSP);
    }

    // Buat kunci baru jika belum ada
    final random = Random.secure();
    final key = List<int>.generate(32, (_) => random.nextInt(256));
    final keyB64 = base64.encode(key);
    await _secureStorage.write(key: _hiveKeyPrefsKey, value: keyB64);
    return key;
  }

  static Future<void> init() async {
    await Hive.initFlutter();

    if (!Hive.isAdapterRegistered(0)) {
      Hive.registerAdapter(TaskModelAdapter());
    }
    if (!Hive.isAdapterRegistered(1)) {
      Hive.registerAdapter(UserModelAdapter());
    }

    _encryptionKey = await _loadOrCreateEncryptionKey();
    _usersBox = await _openBox<UserModel>(_usersBoxName);
  }

  // ── Database User/Akun ─────────────────────────────────────────────────────

  static Box<UserModel> get usersBox {
    if (_usersBox == null || !_usersBox!.isOpen) {
      throw Exception('Database User belum diinisialisasi');
    }
    return _usersBox!;
  }

  /// Hash password menggunakan PBKDF2-HMAC-SHA256 dengan salt acak.
  /// Format hasil: "${base64Salt}:${iterations}:${base64DerivedKey}"
  static String hashPassword(String password) {
    final random = Random.secure();
    final salt = List<int>.generate(_saltLength, (_) => random.nextInt(256));
    final derived = _pbkdf2HmacSha256(password, salt, _pbkdf2Iterations);
    final saltB64 = base64.encode(salt);
    final keyB64 = base64.encode(derived);
    return '$saltB64:$_pbkdf2Iterations:$keyB64';
  }

  /// Memverifikasi password terhadap hash tersimpan.
  /// Menerima format baru (PBKDF2) maupun format lama (SHA-256 polos).
  /// Kembalikan true jika cocok.
  static bool verifyPassword(String password, String storedHash) {
    final parts = storedHash.split(':');

    // Format baru: salt:iterations:derivedKey
    if (parts.length == 3) {
      try {
        final salt = base64.decode(parts[0]);
        final iterations = int.parse(parts[1]);
        final storedKeyB64 = parts[2];
        final computed = _pbkdf2HmacSha256(password, salt, iterations);
        final computedB64 = base64.encode(computed);
        return computedB64 == storedKeyB64;
      } catch (_) {
        return false;
      }
    }

    // Format lama: SHA-256 polos
    final hash = sha256.convert(utf8.encode(password)).toString();
    return hash == storedHash;
  }

  /// PBKDF2-HMAC-SHA256 implementation (RFC 2898).
  static List<int> _pbkdf2HmacSha256(
      String password, List<int> salt, int iterations) {
    final keyBytes = utf8.encode(password);
    const hashLen = 32; // SHA-256 output length

    List<int> intToBytes(int value) {
      return [
        (value >> 24) & 0xFF,
        (value >> 16) & 0xFF,
        (value >> 8) & 0xFF,
        value & 0xFF,
      ];
    }

    List<int> xor(List<int> a, List<int> b) {
      return List.generate(a.length, (i) => a[i] ^ b[i]);
    }

    List<int> hmacSha256(List<int> key, List<int> data) {
      return Hmac(sha256, key).convert(data).bytes;
    }

    final result = <int>[];
    final blockCount = (_derivedKeyLength / hashLen).ceil();

    for (int i = 1; i <= blockCount; i++) {
      final u1Input = [...salt, ...intToBytes(i)];
      var u = hmacSha256(keyBytes, u1Input);
      var f = List<int>.from(u);

      for (int j = 1; j < iterations; j++) {
        u = hmacSha256(keyBytes, u);
        f = xor(f, u);
      }

      result.addAll(f);
    }

    return result.sublist(0, _derivedKeyLength);
  }

  static Future<UserModel> daftarUser(String username, String password) async {
    final cleanUsername = username.trim().toLowerCase();

    final exists = usersBox.values.any((u) => u.username == cleanUsername);
    if (exists) {
      throw Exception('Username "$username" sudah digunakan');
    }

    final id = DateTime.now().millisecondsSinceEpoch.toString();
    final user = UserModel(
      id: id,
      username: cleanUsername,
      passwordHash: hashPassword(password),
      tanggalDibuat: DateTime.now(),
    );

    await usersBox.put(id, user);
    return user;
  }

  static Future<UserModel?> verifikasiUser(String username, String password) async {
    final cleanUsername = username.trim().toLowerCase();

    try {
      final user = usersBox.values.firstWhere(
        (u) => u.username == cleanUsername,
      );

      if (!verifyPassword(password, user.passwordHash)) {
        return null;
      }

      // Migrate hash lama (SHA-256 polos) ke format PBKDF2 saat login berhasil.
      final isOldFormat = user.passwordHash.split(':').length != 3;
      if (isOldFormat) {
        user.passwordHash = hashPassword(password);
        await updateUser(user);
      }

      return user;
    } catch (_) {
      return null;
    }
  }

  static UserModel? ambilUserById(String id) {
    return usersBox.get(id);
  }

  static Future<void> updateUser(UserModel user) async {
    await usersBox.put(user.id, user);
  }

  // ── Database Tugas (Isolated per-User) ──────────────────────────────────────

  /// Buka box terenkripsi. Jika box lama belum terenkripsi, migrasikan datanya
  /// lalu buka ulang dengan enkripsi agar data lama tidak hilang.
  static Future<Box<T>> _openBox<T>(String name) async {
    try {
      return await Hive.openBox<T>(name, encryptionKey: _encryptionKey);
    } on HiveError {
      final legacy = await Hive.openBox<T>(name);
      final entries = Map<dynamic, T>.from(legacy.toMap());
      await legacy.close();
      await Hive.deleteBoxFromDisk(name);
      final box = await Hive.openBox<T>(name, encryptionKey: _encryptionKey);
      await box.putAll(entries);
      return box;
    }
  }

  static Future<void> initUserSession(String userId) async {
    if (_tasksBox != null && _tasksBox!.isOpen) {
      await _tasksBox!.close();
    }
    _tasksBox = await _openBox<TaskModel>('tasks_$userId');
  }

  static Future<void> closeUserSession() async {
    if (_tasksBox != null && _tasksBox!.isOpen) {
      await _tasksBox!.close();
      _tasksBox = null;
    }
  }

  static Box<TaskModel> get tasksBox {
    if (_tasksBox == null || !_tasksBox!.isOpen) {
      throw Exception('Silakan login terlebih dahulu untuk mengakses tugas');
    }
    return _tasksBox!;
  }

  static Future<void> tambahTask(TaskModel task) async {
    await tasksBox.put(task.id, task);
  }

  static Future<void> updateTask(TaskModel task) async {
    await tasksBox.put(task.id, task);
  }

  static Future<void> hapusTask(String id) async {
    await tasksBox.delete(id);
  }

  static List<TaskModel> ambilSemuaTask() {
    return tasksBox.values.toList();
  }

  static TaskModel? ambilTaskById(String id) {
    return tasksBox.get(id);
  }
}
