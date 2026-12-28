import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../config.dart';

/// Fábrica central de FlutterSecureStorage.
///
/// Em produção devolve a configuração de sempre (EncryptedSharedPreferences no
/// Android, Keychain no iOS). Em TEST_ENV usa um NAMESPACE separado
/// (`sharedPreferencesName` no Android, `accountName` no iOS) para que o build
/// de teste não leia nem sobrescreva as chaves de produção — em especial
/// `nostr_private_key` / `nostr_public_key`, que são globais (não por pubkey).
///
/// Sem isso, logar com uma npub de teste no build de teste SOBRESCREVERIA a
/// chave de produção do aparelho.
class SecureStorageFactory {
  SecureStorageFactory._();

  static const String _testNamespace = 'bro_test';

  static FlutterSecureStorage create() => FlutterSecureStorage(
        aOptions: AndroidOptions(
          encryptedSharedPreferences: true,
          sharedPreferencesName:
              AppConfig.testEnv ? '${_testNamespace}_prefs' : null,
        ),
        iOptions: IOSOptions(
          accessibility: KeychainAccessibility.first_unlock,
          // O default do plugin é 'flutter_secure_storage_service'; passar
          // null mudaria o namespace de produção.
          accountName: AppConfig.testEnv
              ? _testNamespace
              : AppleOptions.defaultAccountName,
        ),
      );
}
