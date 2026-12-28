import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, Platform;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:breez_sdk_spark_flutter/breez_sdk_spark.dart' as spark;
import 'package:path_provider/path_provider.dart';
import 'package:bip39/bip39.dart' as bip39;
import 'package:bro_app/services/log_utils.dart';
import 'package:bro_app/services/provider_payment_guard.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../config.dart';
import '../config/breez_config.dart';
import '../services/storage_service.dart';
import '../services/brix_relay_service.dart';
import '../services/tor_service.dart';

/// Self-custodial Lightning provider using Breez SDK Spark (Nodeless)
class BreezProvider with ChangeNotifier {
  static bool _rustLibInitialized = false;
  spark.BreezSdk? _sdk;
  bool _isInitialized = false;

  /// v748 (A3): existe uma seed legada no aparelho esperando decisão do
  /// usuário (diálogo na home). Enquanto true, a carteira NÃO inicializou.
  bool _legacySeedPending = false;
  bool get legacySeedPending => _legacySeedPending;

  /// v748 (A3): decisão do usuário no diálogo da seed legada.
  /// adopt=true → promove a seed legada pra conta atual e inicializa com ela.
  /// adopt=false → marca como perguntado e inicializa do zero (seed nova).
  Future<void> resolveLegacySeed({required bool adopt}) async {
    final pubkey = await StorageService().getNostrPublicKey();
    if (pubkey != null) {
      await StorageService().markSeedMigrationAsked(pubkey);
      if (adopt) {
        await StorageService().promoteLegacySeedToUser(pubkey);
      }
    }
    _legacySeedPending = false;
    await initialize();
  }

  bool _isLoading = false;
  bool _isInitializing = false;
  String? _error;
  String? _mnemonic;
  StreamSubscription<spark.SdkEvent>? _eventsSub;

  // Estado de segurança da carteira
  bool _isNewWallet = false; // True se carteira acabou de ser criada
  bool _seedRecoveryNeeded = false; // True se houve problema ao recuperar seed

  // Callback para notificar pagamentos recebidos
  // Parâmetros: paymentId, amountSats, paymentHash (opcional)
  Function(String paymentId, int amountSats, String? paymentHash)?
      onPaymentReceived;

  // Callback para notificar pagamentos ENVIADOS
  // Parâmetros: paymentId, amountSats, paymentHash (opcional)
  // Usado para atualizar ordens para 'completed' automaticamente
  Function(String paymentId, int amountSats, String? paymentHash)?
      onPaymentSent;

  String? _lastPaymentId;
  int? _lastPaymentAmount;
  String?
      _lastPaymentHash; // PaymentHash do último pagamento para verificação precisa

  spark.BreezSdk? get sdk => _sdk;
  bool get isInitialized => _isInitialized;
  bool get isLoading => _isLoading;
  bool get isInitializing => _isInitializing;
  String? get error => _error;
  String? get mnemonic => _mnemonic;
  String? get lastPaymentId => _lastPaymentId;
  int? get lastPaymentAmount => _lastPaymentAmount;
  String? get lastPaymentHash => _lastPaymentHash; // Getter para verificação
  bool get isNewWallet => _isNewWallet; // Para mostrar alerta de backup
  bool get seedRecoveryNeeded =>
      _seedRecoveryNeeded; // Para mostrar alerta de erro

  void _setLoading(bool v) {
    _isLoading = v;
    notifyListeners();
  }

  void _setError(String? e) {
    _error = e;
    notifyListeners();
  }

  /// Initialize Breez SDK with mnemonic
  /// If mnemonic is null, generates a new one
  Future<bool> initialize({String? mnemonic}) async {
    // Skip Breez SDK on Windows/Web (not supported)
    if (kIsWeb || (!Platform.isAndroid && !Platform.isIOS)) {
      broLog('🚫 Breez SDK não suportado nesta plataforma (Windows/Web/Linux)');
      _isInitialized = false;
      _setLoading(false);
      return false;
    }

    // Se já está inicializado, verificar se a seed é a mesma
    if (_isInitialized && mnemonic != null && _mnemonic != null) {
      // Comparar primeiras 2 palavras para ver se é a mesma seed
      final currentWords = _mnemonic!.split(' ').take(2).join(' ');
      final newWords = mnemonic.split(' ').take(2).join(' ');

      if (currentWords != newWords) {
        broLog('⚠️ SDK inicializado com seed DIFERENTE!');
        broLog('🔄 Reinicializando com seed correta...');

        // Forçar reinicialização com a nova seed
        return await reinitializeWithNewSeed(mnemonic);
      } else {
        broLog('✅ SDK já inicializado com a seed correta');
        return true;
      }
    }

    if (_isInitialized) {
      broLog('✅ SDK já inicializado');
      return true;
    }

    if (_isLoading) {
      broLog('⏳ SDK já está sendo inicializado, aguardando...');
      // Aguardar inicialização em andamento COM TIMEOUT
      int waitCount = 0;
      const maxWait = 300; // 30 segundos máximo (300 x 100ms)
      await Future.doWhile(() async {
        await Future.delayed(const Duration(milliseconds: 100));
        waitCount++;
        if (waitCount >= maxWait) {
          broLog('⏰ TIMEOUT esperando inicialização! Forçando reset...');
          _isLoading = false; // Forçar reset do estado
          _isInitializing = false;
          return false; // Sair do loop
        }
        return _isLoading && !_isInitialized;
      });

      if (_isInitialized) {
        return true;
      }
      // Se deu timeout, continuar com nova inicialização
      broLog('🔄 Continuando com nova inicialização após timeout...');
    }

    _isInitializing = true;
    _setLoading(true);
    _setError(null);

    broLog('⚡ Iniciando Breez SDK Spark...');

    try {
      // Initialize RustLib (flutter_rust_bridge) if not already initialized
      if (!_rustLibInitialized) {
        broLog('🔧 Inicializando flutter_rust_bridge...');
        await spark.BreezSdkSparkLib.init();
        _rustLibInitialized = true;
        broLog('✅ flutter_rust_bridge inicializado');
      }

      // CRÍTICO: A seed do Breez DEVE ser vinculada ao usuário Nostr!
      // Se o usuário logou com NIP-06 (seed), usamos a MESMA seed para o Breez.
      // Isso garante que: mesma conta Nostr = mesmo saldo Bitcoin = SEMPRE!

      if (mnemonic != null) {
        // Seed fornecida explicitamente (derivada da chave Nostr ou NIP-06)
        // USAR SEMPRE A SEED FORNECIDA - ela é determinística!
        _mnemonic = mnemonic;
        _isNewWallet = false;

        // Salvar a seed (se já existir igual, não faz nada)
        await StorageService().saveBreezMnemonic(_mnemonic!);

        broLog(
            '🔑 Usando seed FORNECIDA (${_mnemonic!.split(' ').length} palavras)');
      } else {
        // Buscar seed salva para este usuário
        broLog('');
        broLog('═══════════════════════════════════════════════════════════');
        broLog('🔍 BREEZ: Buscando seed do usuário atual...');
        broLog('═══════════════════════════════════════════════════════════');

        // BUSCA: Sempre com pubkey do usuário atual para evitar pegar seed de outro usuário
        final pubkey = await StorageService().getNostrPublicKey();
        String? savedMnemonic;

        if (pubkey != null) {
          broLog('   Pubkey: ${pubkey.substring(0, 16)}...');
          savedMnemonic =
              await StorageService().getBreezMnemonic(forPubkey: pubkey);
        } else {
          broLog('⚠️ Nenhum pubkey encontrado! Seed não será carregada.');
        }

        if (savedMnemonic != null &&
            savedMnemonic.isNotEmpty &&
            savedMnemonic.split(' ').length == 12) {
          _mnemonic = savedMnemonic;
          _isNewWallet = false;
          broLog('✅ Seed EXISTENTE encontrada!');
          broLog(
              '   Seed carregada (${savedMnemonic.split(' ').length} palavras)');
        } else {
          // v748 (auditoria A3): se existe seed LEGADA no aparelho e ainda
          // não perguntamos ao usuário, NÃO gerar seed nova agora — a seed
          // nova ocuparia o slot per-user e esconderia a carteira legada pra
          // sempre. Adiar a init; a home mostra o diálogo "é sua?".
          if (pubkey != null) {
            final asked = await StorageService().wasSeedMigrationAsked(pubkey);
            final legacy =
                asked ? null : await StorageService().getLegacyMasterSeed();
            if (legacy != null) {
              broLog(
                  '⏸️ A3: seed legada presente e migração não decidida — adiando init da carteira (diálogo na home)');
              _legacySeedPending = true;
              notifyListeners();
              return false; // não inicializou — aguardando decisão do usuário
            }
          }
          // ÚLTIMA TENTATIVA: O getBreezMnemonic agora busca em 6 fontes diferentes
          // Se chegou aqui, realmente não existe seed
          broLog('');
          broLog('⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️');
          broLog('🆕 NENHUMA SEED encontrada em NENHUM local!');
          broLog('   Gerando NOVA seed...');
          broLog('   Se você tinha saldo, precisa IMPORTAR a seed!');
          broLog('⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️⚠️');
          broLog('');
          _mnemonic = bip39.generateMnemonic();
          await StorageService().saveBreezMnemonic(_mnemonic!);
          _isNewWallet = true;
          _seedRecoveryNeeded = true;
          broLog(
              '🆕 Nova seed gerada (${_mnemonic!.split(' ').length} palavras)');
        }
        broLog('═══════════════════════════════════════════════════════════');
      }

      final seedWords = _mnemonic!.split(' ');
      broLog('🔐 SEED: ${seedWords.length} palavras carregadas');

      // Create seed from mnemonic
      final seed = spark.Seed.mnemonic(mnemonic: _mnemonic!);

      // Get storage directory - ÚNICO por usuário Nostr!
      final appDir = await getApplicationDocumentsDirectory();
      final pubkey = await StorageService().getNostrPublicKey();
      final userDirSuffix = pubkey != null ? '_${pubkey.substring(0, 8)}' : '';
      final storageDir = '${appDir.path}/${AppConfig.breezDirPrefix}$userDirSuffix';

      broLog('📁 Storage dir: $storageDir');

      // Create config
      final network = BreezConfig.useMainnet
          ? spark.Network.mainnet
          : spark.Network.regtest;
      final config = spark.defaultConfig(network: network).copyWith(
            apiKey: BreezConfig.apiKey,
          );

      broLog('⚡ Conectando ao Breez SDK ($network)...');
      _legacySeedPending = false;

      // Connect to SDK
      _sdk = await spark.connect(
        request: spark.ConnectRequest(
          config: config,
          seed: seed,
          storageDir: storageDir,
        ),
      );

      _isInitialized = true;
      broLog('✅ Breez SDK Spark inicializado com sucesso!');

      // Listen to events
      _eventsSub = _sdk!.addEventListener().listen(_handleSdkEvent);

      // Sync wallet in background (n�o await para n�o bloquear)
      _syncWalletInBackground();

      return true;
    } catch (e) {
      _setError('Erro ao inicializar Breez SDK: $e');
      broLog('? Erro inicializando Breez SDK: $e');
      return false;
    } finally {
      _isInitializing = false;
      _setLoading(false);
    }
  }

  /// CRÍTICO: Chamado quando o usuário faz login com outra conta Nostr
  /// Isso DESCONECTA o SDK e PERMITE nova inicialização com a seed do novo usuário
  Future<void> resetForNewUser() async {
    broLog('🔄 RESETANDO SDK para novo usuário Nostr...');

    // 1. Cancelar subscription de eventos
    if (_eventsSub != null) {
      await _eventsSub!.cancel();
      _eventsSub = null;
      broLog('✅ Event subscription cancelada');
    }

    // 2. Desconectar SDK atual
    if (_sdk != null) {
      try {
        await _sdk!.disconnect();
        broLog('✅ SDK desconectado');
      } catch (e) {
        broLog('⚠️ Erro ao desconectar SDK (ignorando): $e');
      }
      _sdk = null;
    }

    // 3. Limpar estado - CRÍTICO: permite nova inicialização
    _isInitialized = false;
    _isLoading = false;
    _error = null;
    _mnemonic = null;
    _lastPaymentId = null;
    _lastPaymentAmount = null;
    _isNewWallet = false;
    _seedRecoveryNeeded = false;

    broLog('✅ SDK resetado - pronto para novo usuário');
    notifyListeners();
  }

  /// REINICIALIZAR SDK com nova seed (forçado)
  /// Usado quando o usuário restaura uma carteira diferente
  Future<bool> reinitializeWithNewSeed(String newMnemonic) async {
    broLog('🔄 REINICIALIZANDO SDK com nova seed...');

    // 1. Resetar SDK primeiro
    await resetForNewUser();

    // 2. Limpar storage directory antigo para forçar resync
    try {
      final appDir = await getApplicationDocumentsDirectory();
      final storageDir = Directory('${appDir.path}/breez_spark');
      if (await storageDir.exists()) {
        await storageDir.delete(recursive: true);
        broLog('🗑️ Storage directory limpo');
      }
    } catch (e) {
      broLog('⚠️ Erro ao limpar storage (ignorando): $e');
    }

    // 3. Salvar nova seed COM FORÇA (reinitialize é chamado intencionalmente)
    await StorageService().forceUpdateBreezMnemonic(newMnemonic);

    // 4. Reinicializar com a nova seed
    broLog('🔄 Reinicializando SDK com nova seed...');
    return await initialize(mnemonic: newMnemonic);
  }

  /// Force sync da carteira atual
  Future<void> forceSyncWallet() async {
    if (_sdk == null) {
      broLog('⚠️ SDK não inicializado');
      return;
    }

    try {
      broLog('🔄 Forçando sincronização da carteira...');
      await _sdk!.syncWallet(request: spark.SyncWalletRequest());

      final info = await _sdk!.getInfo(request: spark.GetInfoRequest());
      broLog('✅ Sincronização forçada concluída');
      broLog('💰 Saldo após sync: ${info.balanceSats} sats');

      notifyListeners();
    } catch (e) {
      broLog('❌ Erro ao forçar sync: $e');
      _setError('Erro ao sincronizar: $e');
    }
  }

  /// Handle SDK events
  void _handleSdkEvent(spark.SdkEvent event) {
    broLog('🔔 Evento do SDK recebido: ${event.runtimeType}');

    if (event is spark.SdkEvent_PaymentSucceeded) {
      final payment = event.payment;
      broLog(
          '💰 PAGAMENTO RECEBIDO! Payment: ${payment.id}, Amount: ${payment.amount} sats');

      // Extrair paymentHash do pagamento para identificação precisa
      String? paymentHash;
      // v874: preimage = prova criptografica (sha256(preimage) == paymentHash).
      // E a UNICA chave que o destinatario tambem consegue ver no extrato dele
      // (a coinos expoe sha256(preimage) como 'ref'). Persistir aqui permite
      // cruzar qualquer recebimento com o envio que o originou.
      String? preimage;
      if (payment.details is spark.PaymentDetails_Lightning) {
        final htlc = (payment.details as spark.PaymentDetails_Lightning)
            .htlcDetails;
        paymentHash = htlc.paymentHash;
        preimage = htlc.preimage;
        broLog('🔑 PaymentHash (Lightning): $paymentHash');
      } else if (payment.details is spark.PaymentDetails_Spark) {
        final sparkDetails = payment.details as spark.PaymentDetails_Spark;
        // Use payment.id as hash identifier for Spark payments
        paymentHash = payment.id;
        broLog(
            '🔑 PaymentHash (Spark): id=${payment.id.substring(0, 16)}..., desc=${sparkDetails.invoiceDetails?.description ?? "null"}');
      }

      // Salvar último pagamento
      _lastPaymentId = payment.id;
      _lastPaymentAmount = payment.amount.toInt();
      _lastPaymentHash = paymentHash;

      // CRÍTICO: Persistir pagamento IMEDIATAMENTE para não perder
      _persistPayment(payment.id, payment.amount.toInt(),
          paymentHash: paymentHash, preimage: preimage);

      // Also persist BRIX payments locally for wallet fallback
      String? desc;
      if (payment.details is spark.PaymentDetails_Lightning) {
        desc = (payment.details as spark.PaymentDetails_Lightning).description;
      } else if (payment.details is spark.PaymentDetails_Spark) {
        desc = (payment.details as spark.PaymentDetails_Spark)
            .invoiceDetails
            ?.description;
      }
      if (desc != null && (desc.contains('BRIX') || desc == 'BRIX Payment')) {
        // Import not needed - use fully qualified static call
        _persistBrixPaymentLocally(payment.amount.toInt(), desc, paymentHash);
      }

      // CRÍTICO: Chamar o callback se estiver registrado!
      // Isso permite que a tela de ordem atualize o status para "payment_received"
      if (onPaymentReceived != null) {
        broLog('🎉 Chamando callback onPaymentReceived com paymentHash!');
        onPaymentReceived!(payment.id, payment.amount.toInt(), paymentHash);
      } else {
        broLog(
            '⚠️ Pagamento recebido mas callback não registrado - a tela de ordem precisa estar aberta');
      }

      // Notificar listeners para atualizar UI
      notifyListeners();
    } else if (event is spark.SdkEvent_PaymentFailed) {
      broLog('❌ PAGAMENTO FALHOU! Payment: ${event.payment.id}');
    } else if (event is spark.SdkEvent_Synced) {
      // v983 [CPU]: `Synced` chega 1x por minuto e NAO muda nada visivel.
      //
      // Antes ele caia no `notifyListeners()` do fim do handler, que
      // reconstruia a arvore de widgets inteira a cada minuto (medido: 25
      // rebuilds em 10 min). O saldo ja e atualizado pelos eventos de
      // pagamento e pelo `refresh()`.
      broLog('🔄 Wallet sincronizada');
      _checkBalanceAfterSync();
      return;
    } else if (event is spark.SdkEvent_UnclaimedDeposits) {
      // CRÍTICO: Há depósitos on-chain não reivindicados!
      // Isso acontece quando alguém envia BTC on-chain para o endereço de swap
      final deposits = event.unclaimedDeposits;
      broLog('💎 DEPÓSITOS ON-CHAIN NÃO REIVINDICADOS: ${deposits.length}');
      _processUnclaimedDepositsFromEvent(deposits);
    }

    notifyListeners();
  }

  /// Processar depósitos on-chain não reivindicados (vindos do evento)
  Future<void> _processUnclaimedDepositsFromEvent(
      List<spark.DepositInfo> deposits) async {
    if (_sdk == null || deposits.isEmpty) return;

    try {
      broLog('💰 Processando ${deposits.length} depósitos pendentes!');

      for (final deposit in deposits) {
        // DepositInfo tem: txid, vout, amountSats, refundTx?, refundTxId?, claimError?
        broLog(
            '   📦 Depósito: txid=${deposit.txid}, vout=${deposit.vout}, amount=${deposit.amountSats} sats');

        // Verificar se já teve erro ao tentar claim
        // IMPORTANTE: Se o erro foi "feeExceeded", podemos tentar com fee maior!
        if (deposit.claimError != null) {
          final errorStr = deposit.claimError.toString();
          broLog('   ⚠️ Depósito com erro anterior: $errorStr');

          // Se NÃO for erro de fee, pular
          if (!errorStr.contains('FeeExceed')) {
            broLog('   ❌ Erro não recuperável, pulando...');
            continue;
          }
          broLog('   🔄 Erro de fee - tentando com fee maior...');
        }

        // Processar/claim o depósito
        // O SDK só emite SdkEvent_UnclaimedDeposits quando há confirmações suficientes
        try {
          broLog(
              '   ⚡ Reivindicando depósito de ${deposit.amountSats} sats...');

          // Permitir até 25% do valor como taxa máxima (mínimo 500 sats)
          final maxFeeSats = deposit.amountSats ~/ BigInt.from(4);
          final feeLimit =
              maxFeeSats < BigInt.from(500) ? BigInt.from(500) : maxFeeSats;
          broLog('   💰 Fee máximo permitido: $feeLimit sats');

          final response = await _sdk!.claimDeposit(
            request: spark.ClaimDepositRequest(
              txid: deposit.txid,
              vout: deposit.vout,
              maxFee: spark.MaxFee.fixed(amount: feeLimit),
            ),
          );

          // Spark v0.25.0: `payment` passou a ser anulável. Só logar/persistir
          // se a reivindicação realmente retornou um pagamento.
          final responsePayment = response.payment;
          if (responsePayment != null) {
            broLog(
                '   ✅ Depósito reivindicado! Payment ID: ${responsePayment.id}');
            // Persistir como pagamento recebido
            _persistPayment(responsePayment.id, responsePayment.amount.toInt());
          } else {
            broLog(
                '   ⚠️ Depósito reivindicado sem payment retornado (txid=${deposit.txid})');
          }
        } catch (e) {
          broLog('   ⚠️ Erro ao reivindicar depósito: $e');
        }
      }

      // Forçar sync após processar depósitos
      await forceSyncWallet();
    } catch (e) {
      broLog('❌ Erro ao processar depósitos: $e');
    }
  }

  /// Persist BRIX payment via BrixRelayService static method
  Future<void> _persistBrixPaymentLocally(
      int amountSats, String description, String? paymentHash) async {
    await BrixRelayService.persistBrixPayment(
      amountSats: amountSats,
      description: description,
      paymentHash: paymentHash,
    );
  }

  /// Persistir pagamento no SharedPreferences para nunca perder
  Future<void> _persistPayment(String paymentId, int amountSats,
      {String? paymentHash, String? preimage}) async {
    try {
      final prefs = await SharedPreferences.getInstance();

      // Carregar lista existente
      final paymentsJson = prefs.getString('lightning_payments') ?? '[]';
      final List<dynamic> payments = json.decode(paymentsJson);

      // Verificar se já existe
      if (payments.any((p) => p['id'] == paymentId)) {
        broLog('💾 Pagamento $paymentId já registrado');
        return;
      }

      // Adicionar novo pagamento com paymentHash para identificação precisa
      payments.add({
        'id': paymentId,
        'amountSats': amountSats,
        'paymentHash': paymentHash, // IMPORTANTE para reconciliação precisa
        // v874: preimage permite cruzar com o extrato do destinatário
        // (sha256(preimage) == paymentHash == 'ref' no extrato da coinos).
        if (preimage != null) 'preimage': preimage,
        'receivedAt': DateTime.now().toIso8601String(),
        'reconciled': false,
      });

      await prefs.setString('lightning_payments', json.encode(payments));
      broLog(
          '💾 PAGAMENTO PERSISTIDO: $paymentId ($amountSats sats, hash: ${paymentHash?.substring(0, 8) ?? "N/A"}...)');
    } catch (e) {
      broLog('❌ ERRO CRÍTICO ao persistir pagamento: $e');
    }
  }

  /// Recuperar pagamentos não reconciliados (para reconciliação manual)
  Future<List<Map<String, dynamic>>> getUnreconciledPayments() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final paymentsJson = prefs.getString('lightning_payments') ?? '[]';
      final List<dynamic> payments = json.decode(paymentsJson);

      return payments
          .where((p) => p['reconciled'] != true)
          .map((p) => Map<String, dynamic>.from(p))
          .toList();
    } catch (e) {
      broLog('❌ Erro ao recuperar pagamentos: $e');
      return [];
    }
  }

  /// Marcar pagamento como reconciliado
  Future<void> markPaymentReconciled(String paymentId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final paymentsJson = prefs.getString('lightning_payments') ?? '[]';
      final List<dynamic> payments = json.decode(paymentsJson);

      final index = payments.indexWhere((p) => p['id'] == paymentId);
      if (index != -1) {
        payments[index]['reconciled'] = true;
        payments[index]['reconciledAt'] = DateTime.now().toIso8601String();
        await prefs.setString('lightning_payments', json.encode(payments));
        broLog('✅ Pagamento $paymentId marcado como reconciliado');
      }
    } catch (e) {
      broLog('❌ Erro ao marcar pagamento: $e');
    }
  }

  /// Verificar saldo após sincronização
  Future<void> _checkBalanceAfterSync() async {
    if (_sdk == null) return;
    try {
      final info = await _sdk!.getInfo(request: spark.GetInfoRequest());
      broLog('?? Saldo atual: ${info.balanceSats} sats');
    } catch (e) {
      broLog('?? Erro ao verificar saldo: $e');
    }
  }

  /// Limpar último pagamento (após ser processado)
  void clearLastPayment() {
    _lastPaymentId = null;
    _lastPaymentAmount = null;
  }

  /// Sync wallet in background without blocking
  Future<void> _syncWalletInBackground() async {
    if (_sdk == null) return;

    try {
      broLog('🔄 Sincronizando carteira em background...');
      await _sdk!.syncWallet(request: spark.SyncWalletRequest());
      broLog('✅ Carteira sincronizada');

      // Get initial balance - LOG DETALHADO
      final info = await _sdk!.getInfo(request: spark.GetInfoRequest());
      broLog('═══════════════════════════════════════');
      broLog('💰 INFO DO SDK BREEZ SPARK:');
      broLog('   balanceSats: ${info.balanceSats}');
      broLog('═══════════════════════════════════════');

      // PERFORMANCE: Apenas contar pagamentos (sem listar individualmente)
      final paymentsResp = await _sdk!.listPayments(
        request: spark.ListPaymentsRequest(limit: 100),
      );
      broLog('📋 Pagamentos encontrados: ${paymentsResp.payments.length}');

      // Verificar pagamentos persistidos localmente (que deveriam ter sido recebidos)
      final prefs = await SharedPreferences.getInstance();
      final localPayments = prefs.getString('lightning_payments') ?? '[]';
      broLog('💾 PAGAMENTOS PERSISTIDOS LOCALMENTE: $localPayments');

      notifyListeners();
    } catch (e) {
      broLog('❌ Erro ao sincronizar carteira: $e');
    }
  }

  /// Create a Lightning invoice.
  /// v562: [amountSats] e opcional. Se null, gera invoice de valor aberto
  /// (qualquer valor pode ser pago).
  Future<Map<String, dynamic>?> createInvoice({
    int? amountSats,
    String? description,
  }) async {
    // Garantir que SDK está inicializado
    if (!_isInitialized) {
      broLog('⚠️ SDK não inicializado, tentando inicializar...');
      final success = await initialize();
      if (!success) {
        _setError('Falha ao inicializar SDK');
        return {'success': false, 'error': 'Falha ao inicializar SDK'};
      }
    }

    if (_sdk == null) {
      _setError('SDK não disponível após inicialização');
      return {'success': false, 'error': 'SDK não disponível'};
    }

    _setError(null);

    broLog('⚡ Criando invoice de ${amountSats ?? "<qualquer valor>"} sats...');
    broLog('📝 Descrição: ${description ?? "Pagamento Bro"}');

    // Retry logic para erros transientes do SDK (como RangeError)
    int retries = 0;
    const maxRetries = 3;

    while (retries < maxRetries) {
      try {
        // NOTA: Removido syncWallet antes de criar invoice para acelerar
        // O sync é feito periodicamente em background

        final resp = await _sdk!
            .receivePayment(
              request: spark.ReceivePaymentRequest(
                paymentMethod: spark.ReceivePaymentMethod.bolt11Invoice(
                  description: description ?? 'Pagamento Bro',
                  amountSats:
                      amountSats != null ? BigInt.from(amountSats) : null,
                ),
              ),
            )
            .timeout(
              const Duration(seconds: 30),
              onTimeout: () =>
                  throw TimeoutException('receivePayment timeout após 30s'),
            );

        final bolt11 = resp.paymentRequest;
        broLog('✅ Invoice BOLT11 criado: ${bolt11.substring(0, 50)}...');

        // Try to parse to extract payment hash for tracking
        String? paymentHash;
        try {
          final parsed = await _sdk!.parse(input: bolt11).timeout(
                const Duration(seconds: 10),
                onTimeout: () =>
                    throw TimeoutException('parse timeout após 10s'),
              );
          if (parsed is spark.InputType_Bolt11Invoice) {
            paymentHash = parsed.field0.paymentHash;
            broLog('🔑 Payment Hash: $paymentHash');
          }
        } catch (e) {
          broLog('⚠️ Erro ao extrair payment hash: $e');
          // Continua mesmo sem payment hash - não é crítico
        }

        return {
          'success': true,
          'bolt11': bolt11, // Chave esperada pelo wallet_screen
          'invoice': bolt11, // Alias para compatibilidade
          'paymentHash': paymentHash,
          'receiver': 'Breez Spark Wallet',
        };
      } catch (e) {
        retries++;
        final isRangeError = e.toString().contains('RangeError');

        broLog('⚠️ Tentativa $retries/$maxRetries falhou: $e');

        if (isRangeError && retries < maxRetries) {
          // RangeError é erro transiente do SDK - tentar novamente após delay
          broLog(
              '🔄 RangeError detectado - aguardando 500ms antes de retry...');
          await Future.delayed(const Duration(milliseconds: 500));
          continue;
        }

        if (retries >= maxRetries) {
          final errMsg =
              'Erro ao criar invoice após $maxRetries tentativas: $e';
          _setError(errMsg);
          broLog('❌ $errMsg');
          return {'success': false, 'error': errMsg};
        }
      }
    }

    return {'success': false, 'error': 'Erro desconhecido ao criar invoice'};
  }

  /// Ausência no snapshot é not_found, nunca uma falha terminal.
  /// Para o mesmo hash, priorizar liquidado > pendente > falha.
  static Map<String, dynamic> statusDaTentativa(
    List<spark.Payment> pagamentos,
    String paymentHash,
  ) {
    // v972 [CRITICO]: `List<dynamic>` fazia `p.status.name` virar chamada
    // dinamica. `name` de enum e EXTENSAO, entao o acesso dinamico estoura
    // `NoSuchMethodError: Class 'PaymentStatus' has no instance getter 'name'`
    // para QUALQUER pagamento que casasse o hash. Resultado: o app passava a
    // ver todo pagamento como "nao pago" (tela da ordem, deposito, status,
    // monitor, BRIX e todas as reconciliacoes).
    //
    // Com `List<spark.Payment>` o acesso e estatico e o `name` resolve.
    //
    // v972: entre registros do MESMO hash, preferir o melhor desfecho:
    // completed > pending > failed. Antes pegava o primeiro da lista, entao
    // um registro antigo `failed` escondia o `completed` que veio depois.
    spark.Payment? melhor;
    var melhorRank = -1;
    for (final p in pagamentos) {
      final details = p.details;
      if (details is! spark.PaymentDetails_Lightning) continue;
      if (details.htlcDetails.paymentHash.toLowerCase() != paymentHash.toLowerCase()) continue;
      final rank = switch (p.status) {
        spark.PaymentStatus.completed => 2,
        spark.PaymentStatus.pending => 1,
        spark.PaymentStatus.failed => 0,
      };
      if (rank > melhorRank) {
        melhorRank = rank;
        melhor = p;
      }
    }

    if (melhor == null) {
      return {
        'paid': false,
        'status': 'not_found',
        'paymentHash': paymentHash,
      };
    }

    final details =
        melhor.details as spark.PaymentDetails_Lightning;
    return {
      'paid': melhor.status == spark.PaymentStatus.completed,
      'status': melhor.status.name,
      'amountSats': melhor.amount.toString(),
      'paymentHash': paymentHash,
      'preimage': details.htlcDetails.preimage,
      'direction': melhor.paymentType == spark.PaymentType.receive
          ? 'receive'
          : 'send',
    };
  }

  /// Para os fluxos de ordem que já validaram o destino e o valor. Sem
  /// registro durável, nem sequer chamar o SDK. Nunca repetir em timeout.
  Future<Map<String, dynamic>?> enviarInvoiceDaOrdem(
    String orderId,
    String invoice, {
    String? hashValidado,
    bool falhaConfirmada = false,
  }) async {
    if (!isInitialized) return null;
    try {
      var hash = hashValidado;
      if (hash == null) {
        final decoded = await decodeInvoice(invoice);
        if (decoded?['success'] != true) return null;
        hash = decoded?['invoice']?['paymentHash'] as String?;
      }
      await ProviderPaymentGuard.registerBeforeSend(orderId, hash,
          falhaConfirmada: falhaConfirmada);
      return await payInvoice(invoice);
    } catch (_) {
      return null;
    }
  }

  /// Um único snapshot fresco por reconciliação, inclusive após várias
  /// renovações. Não incluir recebimentos nem reutilizar o snapshot no sync seguinte.
  Future<Map<String, dynamic>> Function(String) consultaDeEnvios() {
    Future<List<spark.Payment>>? snapshot;
    Future<List<spark.Payment>> carregar() async {
      final sdk = _sdk;
      if (!_isInitialized || sdk == null) throw StateError('SDK indisponível');
      await sdk.syncWallet(request: spark.SyncWalletRequest());
      final resp = await sdk.listPayments(request: spark.ListPaymentsRequest());
      return resp.payments
          .where((p) => p.paymentType == spark.PaymentType.send)
          .toList(growable: false);
    }

    return (hash) async {
      final lista = await (snapshot ??= carregar());
      return statusDaTentativa(lista, hash);
    };
  }

  Future<Map<String, dynamic>> checkPaymentStatus(String paymentHash) async {
    if (!_isInitialized || _sdk == null) {
      return {'paid': false, 'error': 'SDK nao inicializado'};
    }

    try {
      // Sync wallet first
      await _sdk!.syncWallet(request: spark.SyncWalletRequest());

      final resp = await _sdk!.listPayments(
        request: spark.ListPaymentsRequest(),
      );

      // v971: a busca vive em `statusDaTentativa` (pura, testavel).
      final resultado = statusDaTentativa(resp.payments, paymentHash);
      broLog('Payment $paymentHash status: ${resultado['status']}');
      return resultado;
    } catch (e) {
      broLog('Erro checking payment: $e');
      return {'paid': false, 'error': e.toString()};
    }
  }

  /// DIAGNÓSTICO: Lista todos os pagamentos da carteira para verificar quais ordens foram pagas
  Future<List<Map<String, dynamic>>> getAllPayments() async {
    if (!_isInitialized || _sdk == null) {
      broLog('❌ SDK não inicializado para diagnóstico');
      return [];
    }

    try {
      // PERFORMANCE: Não sincronizar novamente se já sincronizou recentemente
      // getAllPayments é chamado na reconciliação e a wallet já foi sincronizada
      final resp = await _sdk!.listPayments(
        request: spark.ListPaymentsRequest(limit: 100),
      );

      final payments = <Map<String, dynamic>>[];

      broLog(
          '📋 getAllPayments: ${resp.payments.length} pagamentos encontrados');

      for (var p in resp.payments) {
        String? paymentHash;
        String direction = p.paymentType.toString().contains('receive')
            ? 'RECEBIDO'
            : 'ENVIADO';

        if (p.details is spark.PaymentDetails_Lightning) {
          final details = p.details as spark.PaymentDetails_Lightning;
          paymentHash = details.htlcDetails.paymentHash;
        }

        payments.add({
          'id': p.id,
          'amount': p.amount.toInt(),
          'status': p.status.toString(),
          'type': p.paymentType.toString(),
          'direction': direction,
          'paymentHash': paymentHash ?? 'N/A',
          // v747: timestamp pra prova de pagamento por valor+janela
          // (FeeReconcile de taxas órfãs)
          'timestamp': int.tryParse(p.timestamp.toString()) ?? 0,
        });
      }

      return payments;
    } catch (e) {
      broLog('❌ Erro no diagnóstico: $e');
      return [];
    }
  }

  /// EXPORTAÇÃO (pedido Roberto out/2026): lista completa de pagamentos com
  /// todos os campos necessários para o CSV de movimentações. Tudo local.
  Future<List<Map<String, dynamic>>> listPaymentsForExport(
      {int limit = 1000}) async {
    if (!_isInitialized || _sdk == null) return [];
    try {
      final resp = await _sdk!.listPayments(
        request: spark.ListPaymentsRequest(limit: limit),
      );
      final out = <Map<String, dynamic>>[];
      for (var p in resp.payments) {
        String? paymentHash;
        String description = '';
        if (p.details is spark.PaymentDetails_Lightning) {
          final d = p.details as spark.PaymentDetails_Lightning;
          paymentHash = d.htlcDetails.paymentHash;
          description = d.description ?? '';
        }
        out.add({
          'id': p.id,
          'direction': p.paymentType.toString().contains('receive')
              ? 'recebimento'
              : 'envio',
          'amountSats': int.tryParse(p.amount.toString()) ?? 0,
          'feeSats': int.tryParse(p.fees.toString()) ?? 0,
          'timestamp': int.tryParse(p.timestamp.toString()) ?? 0,
          'status': p.status.toString(),
          'method': p.method.toString(),
          'description': description,
          'paymentHash': paymentHash ?? '',
        });
      }
      return out;
    } catch (e) {
      broLog('❌ listPaymentsForExport: $e');
      return [];
    }
  }

  /// DIAGNÓSTICO: Verifica uma lista de paymentHashes para ver quais foram pagos
  Future<Map<String, bool>> checkMultiplePayments(
      List<String> paymentHashes) async {
    if (!_isInitialized || _sdk == null) {
      broLog('❌ SDK não inicializado');
      return {};
    }

    try {
      final resp = await _sdk!.listPayments(
        request: spark.ListPaymentsRequest(limit: 1000),
      );

      // Criar mapa de paymentHash -> pago
      final results = <String, bool>{};

      // Extrair todos os paymentHashes da carteira
      final walletHashes = <String>{};
      for (var p in resp.payments) {
        if (p.details is spark.PaymentDetails_Lightning) {
          final hash = (p.details as spark.PaymentDetails_Lightning)
              .htlcDetails
              .paymentHash;
          if (p.status == spark.PaymentStatus.completed) {
            walletHashes.add(hash);
          }
        }
      }

      // Verificar quais dos hashes fornecidos estão na carteira
      for (var hash in paymentHashes) {
        results[hash] = walletHashes.contains(hash);
      }

      broLog('');
      broLog('🔍 VERIFICAÇÃO DE PAGAMENTOS:');
      for (var entry in results.entries) {
        final icon = entry.value ? '✅ PAGO' : '❌ NÃO PAGO';
        broLog('   ${entry.key.substring(0, 16)}... → $icon');
      }

      return results;
    } catch (e) {
      broLog('❌ Erro verificando pagamentos: $e');
      return {};
    }
  }

  /// Wait for payment to be received (polling fallback).
  /// The Spark SDK no longer exposes waitForPayment; callers should prefer
  /// the event listener (SdkEvent_PaymentSucceeded). This method polls
  /// listPayments every 2s as a compatibility fallback.
  Future<Map<String, dynamic>> waitForPayment({
    required String paymentHash,
    int timeoutSeconds = 300, // 5 minutos
  }) async {
    if (!_isInitialized || _sdk == null) {
      return {'paid': false, 'error': 'SDK não inicializado'};
    }

    broLog('⏳ Aguardando pagamento $paymentHash via polling...');
    final deadline = DateTime.now().add(Duration(seconds: timeoutSeconds));
    try {
      while (DateTime.now().isBefore(deadline)) {
        try {
          final resp = await _sdk!.listPayments(
            request: spark.ListPaymentsRequest(limit: 100),
          );
          for (final p in resp.payments) {
            if (p.details is spark.PaymentDetails_Lightning) {
              final hash = (p.details as spark.PaymentDetails_Lightning)
                  .htlcDetails
                  .paymentHash;
              if (hash == paymentHash &&
                  p.status == spark.PaymentStatus.completed) {
                broLog('✅ Pagamento recebido! Status: ${p.status}');
                return {
                  'paid': true,
                  'status': p.status.toString(),
                  'amountSats': p.amount.toString(),
                  'payment': p,
                };
              }
            }
          }
        } catch (_) {
          // ignore transient errors during polling
        }
        await Future.delayed(const Duration(seconds: 2));
      }
      return {'paid': false, 'error': 'timeout'};
    } catch (e) {
      broLog('❌ Erro aguardando pagamento: $e');
      return {'paid': false, 'error': e.toString()};
    }
  }

  /// Get wallet balance
  Future<Map<String, dynamic>> getBalance() async {
    if (!_isInitialized || _sdk == null) {
      // v876: NÃO devolver balance 0 — isso fazia a UI mostrar "0 sats" como
      // se o usuário tivesse perdido tudo. `ok: false` obriga o chamador a
      // exibir erro em vez de um número inventado.
      return {
        'ok': false,
        'balance': null,
        'error': 'SDK não inicializado',
      };
    }

    try {
      final info = await _sdk!.getInfo(request: spark.GetInfoRequest());
      return {
        'ok': true,
        'balance': info.balanceSats.toString(),
        // Spark SDK GetInfoResponse does not expose pending fields here
        'pendingReceive': '0',
        'pendingSend': '0',
      };
    } catch (e) {
      // v876 [CRÍTICO]: falha de rede NÃO é saldo zero.
      //
      // Caso real 27/11: Orbot em modo VPN bloqueou o SDK Spark. O getInfo
      // falhou, este catch devolvia balance '0', e a carteira exibia
      // "0 sats" com o usuário tendo 32.177 sats. Pânico desnecessário.
      // Leituras parciais (Failed to select leaves) também caem aqui.
      broLog('❌ getBalance falhou (NÃO é saldo zero): $e');
      return {
        'ok': false,
        'balance': null,
        'error': e.toString(),
      };
    }
  }

  /// Create on-chain Bitcoin address for receiving
  Future<Map<String, dynamic>?> createOnchainAddress() async {
    if (!_isInitialized || _sdk == null) {
      return {'success': false, 'error': 'SDK n�o inicializado'};
    }

    try {
      final resp = await _sdk!.receivePayment(
        request: spark.ReceivePaymentRequest(
          paymentMethod: const spark.ReceivePaymentMethod.bitcoinAddress(),
        ),
      );

      // Parse to extract address if needed
      String address = resp.paymentRequest;
      try {
        final parsed = await _sdk!.parse(input: resp.paymentRequest);
        if (parsed is spark.InputType_BitcoinAddress) {
          address = parsed.field0.address;
        }
      } catch (_) {}

      return {
        'success': true,
        'swap': {
          'bitcoinAddress': address,
        },
      };
    } catch (e) {
      return {'success': false, 'error': e.toString()};
    }
  }

  /// RECUPERAÇÃO: Listar e processar depósitos on-chain não reivindicados
  /// Use este método para recuperar fundos que foram enviados mas não processados
  Future<Map<String, dynamic>> recoverUnclaimedDeposits() async {
    if (!_isInitialized || _sdk == null) {
      return {
        'success': false,
        'error': 'SDK não inicializado',
        'deposits': []
      };
    }

    try {
      broLog('🔍 RECUPERAÇÃO: Buscando depósitos não reivindicados...');

      // 1. Sincronizar carteira primeiro
      await _sdk!.syncWallet(request: spark.SyncWalletRequest());
      broLog('✅ Carteira sincronizada');

      // 2. Listar depósitos não reivindicados
      final response = await _sdk!.listUnclaimedDeposits(
        request: const spark.ListUnclaimedDepositsRequest(),
      );

      final deposits = response.deposits;
      broLog('💎 Encontrados ${deposits.length} depósitos não reivindicados');

      if (deposits.isEmpty) {
        // Verificar histórico de pagamentos para diagnóstico
        final payments =
            await _sdk!.listPayments(request: spark.ListPaymentsRequest());
        broLog('📋 Histórico: ${payments.payments.length} pagamentos no total');
        for (final p in payments.payments.take(5)) {
          broLog('   - ${p.id}: ${p.amount} sats, status=${p.status}');
        }

        return {
          'success': true,
          'message': 'Nenhum depósito pendente encontrado',
          'deposits': [],
          'totalPayments': payments.payments.length,
        };
      }

      // 3. Processar cada depósito
      int claimed = 0;
      int failed = 0;
      BigInt totalAmount = BigInt.zero;
      List<Map<String, dynamic>> processedDeposits = [];

      for (final deposit in deposits) {
        broLog(
            '📦 Depósito: txid=${deposit.txid}, vout=${deposit.vout}, amount=${deposit.amountSats} sats');

        // Verificar se já teve erro ao tentar claim
        // IMPORTANTE: Se o erro foi "feeExceeded", podemos tentar com fee maior!
        bool shouldTry = true;
        if (deposit.claimError != null) {
          final errorStr = deposit.claimError.toString();
          broLog('   ⚠️ Depósito com erro anterior: $errorStr');

          // Se NÃO for erro de fee, registrar e pular
          if (!errorStr.contains('FeeExceed')) {
            broLog('   ❌ Erro não recuperável, pulando...');
            processedDeposits.add({
              'txid': deposit.txid,
              'vout': deposit.vout,
              'amount': deposit.amountSats.toString(),
              'status': 'error',
              'error': errorStr,
            });
            failed++;
            shouldTry = false;
          } else {
            broLog('   🔄 Erro de fee - tentando com fee maior...');
          }
        }

        if (!shouldTry) continue;

        try {
          broLog(
              '   ⚡ Reivindicando depósito de ${deposit.amountSats} sats...');

          // Permitir até 25% do valor como taxa máxima (mínimo 500 sats)
          final maxFeeSats = deposit.amountSats ~/ BigInt.from(4);
          final feeLimit =
              maxFeeSats < BigInt.from(500) ? BigInt.from(500) : maxFeeSats;
          broLog('   💰 Fee máximo permitido: $feeLimit sats');

          final claimResponse = await _sdk!.claimDeposit(
            request: spark.ClaimDepositRequest(
              txid: deposit.txid,
              vout: deposit.vout,
              maxFee: spark.MaxFee.fixed(amount: feeLimit),
            ),
          );

          // Spark v0.25.0: `payment` passou a ser anulável.
          final claimPayment = claimResponse.payment;
          broLog('   ✅ Depósito reivindicado! Payment ID: ${claimPayment?.id}');

          // Persistir como pagamento recebido (só se veio um pagamento)
          if (claimPayment != null) {
            _persistPayment(claimPayment.id, claimPayment.amount.toInt());
          }

          processedDeposits.add({
            'txid': deposit.txid,
            'vout': deposit.vout,
            'amount': deposit.amountSats.toString(),
            'status': 'claimed',
            'paymentId': claimPayment?.id,
          });

          claimed++;
          totalAmount += deposit.amountSats;
        } catch (e) {
          broLog('   ❌ Erro ao reivindicar: $e');
          processedDeposits.add({
            'txid': deposit.txid,
            'vout': deposit.vout,
            'amount': deposit.amountSats.toString(),
            'status': 'failed',
            'error': e.toString(),
          });
          failed++;
        }
      }

      // 4. Sincronizar novamente para atualizar saldo
      await _sdk!.syncWallet(request: spark.SyncWalletRequest());
      final info = await _sdk!.getInfo(request: spark.GetInfoRequest());

      broLog(
          '✅ RECUPERAÇÃO COMPLETA: $claimed reivindicados, $failed falhas, saldo atual: ${info.balanceSats} sats');

      notifyListeners();

      return {
        'success': true,
        'claimed': claimed,
        'failed': failed,
        'totalAmount': totalAmount.toString(),
        'newBalance': info.balanceSats.toString(),
        'deposits': processedDeposits,
      };
    } catch (e) {
      broLog('❌ Erro na recuperação: $e');
      return {'success': false, 'error': e.toString(), 'deposits': []};
    }
  }

  /// v991: o destinatário recebe o valor digitado; a taxa de rede, a taxa
  /// BRIX e a reserva saem POR FORA. `totalDebitSats` é o que sai da carteira.
  Future<Map<String, dynamic>> prepareBrixManualPayment({
    required String destination,
    required int amountSats,
    String? comment,
  }) async {
    if (!_isInitialized || _sdk == null) {
      return {'success': false, 'error': 'SDK não inicializado'};
    }
    if (amountSats <= 0) {
      return {'success': false, 'error': 'Valor inválido'};
    }
    try {
      final parsed = await _sdk!.parse(input: destination);
      final payRequest = switch (parsed) {
        spark.InputType_LightningAddress(:final field0) => field0.payRequest,
        spark.InputType_LnurlPay(:final field0) => field0,
        _ => null,
      };
      if (payRequest == null) {
        return {'success': false, 'error': 'Destino BRIX inválido'};
      }
      final prepared = await _sdk!
          .prepareLnurlPay(
            request: spark.PrepareLnurlPayRequest(
              amount: BigInt.from(amountSats),
              payRequest: payRequest,
              comment: comment,
              feePolicy: spark.FeePolicy.feesExcluded,
            ),
          )
          .timeout(const Duration(seconds: 30));
      final invoice = prepared.invoiceDetails.invoice.bolt11;
      final receiverSats =
          ((prepared.invoiceDetails.amountMsat ?? BigInt.zero) ~/
                  BigInt.from(1000))
              .toInt();
      return {
        'success': true,
        'prepared': prepared,
        'invoice': invoice,
        'paymentHash': prepared.invoiceDetails.paymentHash,
        ...BrixRelayService.valoresDoEnvioBrix(
          amountSats: amountSats,
          networkFeeSats: prepared.feeSats.toInt(),
        ),
        'receiverSats': receiverSats,
      };
    } catch (e) {
      broLog('❌ Erro ao preparar envio BRIX: $e');
      return {'success': false, 'error': e.toString()};
    }
  }

  Future<Map<String, dynamic>?> payPreparedBrixPayment(
    dynamic prepared, {
    String? idempotencyKey,
  }) async {
    if (!_isInitialized ||
        _sdk == null ||
        prepared is! spark.PrepareLnurlPayResponse) {
      return {'success': false, 'error': 'SDK não inicializado'};
    }
    try {
      final response = await _sdk!
          .lnurlPay(
            request: spark.LnurlPayRequest(
              prepareResponse: prepared,
              idempotencyKey: idempotencyKey,
            ),
          )
          .timeout(const Duration(seconds: 60));
      final payment = response.payment;
      String? paymentHash;
      String? preimage;
      if (payment.details is spark.PaymentDetails_Lightning) {
        final htlc =
            (payment.details as spark.PaymentDetails_Lightning).htlcDetails;
        paymentHash = htlc.paymentHash;
        preimage = htlc.preimage;
      } else if (payment.details is spark.PaymentDetails_Spark) {
        paymentHash = payment.id;
      }
      onPaymentSent?.call(payment.id, payment.amount.toInt(), paymentHash);
      return {
        'success': true,
        'payment': {
          'id': payment.id,
          'amount': payment.amount.toString(),
          'status': payment.status.toString(),
          'paymentHash': paymentHash,
          'preimage': preimage,
          'fees': payment.fees.toInt(),
        },
      };
    } catch (e) {
      broLog('❌ Erro ao concluir envio BRIX preparado: $e');
      final isTimeout = e is TimeoutException ||
          e.toString().toLowerCase().contains('timeout');
      return {
        'success': false,
        'error': e.toString(),
        'errorType': isTimeout ? 'TIMEOUT_PENDING' : null,
        'mayStillSucceed': isTimeout,
      };
    }
  }

  /// v939: classifica o erro do SDK para saldo insuficiente.
  ///
  /// Antes o filtro era `contains('balance')`, que transformava QUALQUER
  /// erro citando "balance" em "saldo insuficiente" — inclusive falhas
  /// de rede, de sync e de liquidez. Isso escondia a causa real (caso

  ///
  /// Função pura para poder ser testada sem SDK.
  @visibleForTesting
  static bool isInsufficientFundsError(String rawError) {
    final e = rawError.toLowerCase();
    return e.contains('insufficient') ||
        e.contains('not enough funds') ||
        e.contains('insufficientfunds');
  }

  /// v994: o servidor do Spark (CloudFront) recusa a saída do Tor — acontece
  /// com o Orbot em modo VPN, que o app não consegue contornar.
  static bool isTorBlockError(String rawError) {
    final e = rawError.toLowerCase();
    return e.contains('cloudfront') ||
        (e.contains('403') && e.contains('request blocked')) ||
        (e.contains('permissiondenied') && e.contains('awselb'));
  }

  static int preparedNetworkFeeSats(spark.PrepareSendPaymentResponse prepared) {
    final method = prepared.paymentMethod;
    return switch (method) {
      spark.SendPaymentMethod_Bolt11Invoice(
        :final lightningFeeSats,
        :final sparkTransferFeeSats
      ) =>
        (sparkTransferFeeSats ?? lightningFeeSats).toInt(),
      spark.SendPaymentMethod_SparkAddress(:final fee) => fee.toInt(),
      spark.SendPaymentMethod_SparkInvoice(:final fee) => fee.toInt(),
      _ => 0,
    };
  }

  Future<Map<String, dynamic>> prepareInvoicePayment(
    String bolt11, {
    int? amountSats,
  }) async {
    if (!_isInitialized || _sdk == null) {
      return {'success': false, 'error': 'SDK não inicializado'};
    }
    try {
      final parsed = await _sdk!.parse(input: bolt11);
      final invoiceHasAmount = parsed is spark.InputType_Bolt11Invoice &&
          parsed.field0.amountMsat != null;
      final prepared = await _sdk!
          .prepareSendPayment(
            request: spark.PrepareSendPaymentRequest(
              paymentRequest: spark.PaymentRequest.input(input: bolt11),
              amount: !invoiceHasAmount && amountSats != null
                  ? BigInt.from(amountSats)
                  : null,
            ),
          )
          .timeout(const Duration(seconds: 30));
      final networkFeeSats = preparedNetworkFeeSats(prepared);
      return {
        'success': true,
        'prepared': prepared,
        'amountSats': prepared.amount.toInt(),
        'networkFeeSats': networkFeeSats,
      };
    } catch (e) {
      return {'success': false, 'error': e.toString()};
    }
  }

  /// Pay a Lightning invoice (BOLT11) or LNURL/Lightning Address
  ///
  /// [escrowCoverSats] (opcional): sats já recebidos como escrow/depósito para
  /// ESTA liberação (ex.: ordem em que o comprador já pagou o escrow). Quando a
  /// liberação falha por "saldo insuficiente" mas o escrow já cobre o valor,
  /// reconhecemos esse montante — porque os sats do escrow JÁ são do comprador
  /// (a carteira é formada por sats livres + sats travados em escrow). Sem isso,
  /// um comprador honesto ficava travado em "saldo insuficiente" mesmo tendo
  /// pago o escrow (caso real: ordem 3dd5cb49).
  Future<Map<String, dynamic>?> payInvoice(
    String bolt11, {
    int? amountSats,
    int escrowCoverSats = 0,
    String? idempotencyKey,
    dynamic preparedPayment,
  }) async {
    if (!_isInitialized || _sdk == null) {
      return {'success': false, 'error': 'SDK não inicializado'};
    }

    _setError(null);

    broLog('💸 Pagando invoice...');
    broLog(
        '   Input: ${bolt11.substring(0, bolt11.length > 50 ? 50 : bolt11.length)}...');
    if (amountSats != null) {
      broLog('   Amount (manual): $amountSats sats');
    }

    // v876 [CRÍTICO]: o SDK Spark (Rust) NÃO passa pelo proxy SOCKS do Dart.
    // Com o Tor ligado, todo pagamento falhava (PermissionDenied / CloudFront).
    // Suspende o proxy SÓ durante o envio e restaura no finally — a publicação
    // do resultado nos relays acontece depois, já com o Tor de volta.
    return TorService.instance.withTorBypassed(
      () => _payInvoiceInner(
        bolt11,
        amountSats: amountSats,
        escrowCoverSats: escrowCoverSats,
        idempotencyKey: idempotencyKey,
        preparedPayment: preparedPayment,
      ),
      reason: 'pagamento Lightning',
    );
  }

  /// v969: decisao status -> resultado do pagamento. PURA e usada pelo
  /// `_payInvoiceInner` ? o teste importa ESTA funcao, nao uma copia.
  ///
  /// `pending` = HTLC enviado, destinatario ainda nao revelou o preimage.
  /// NAO e sucesso (o provedor nao recebeu) e NAO e falha definitiva (o
  /// dinheiro pode liquidar). O chamador usa `pending` para nao pagar de novo.
  static ({bool success, bool pending}) decidirResultadoDoPagamento(
      String status) {
    switch (status) {
      case 'completed':
        return (success: true, pending: false);
      case 'pending':
        return (success: false, pending: true);
      default:
        return (success: false, pending: false);
    }
  }

  Future<Map<String, dynamic>?> _payInvoiceInner(
    String bolt11, {
    int? amountSats,
    int escrowCoverSats = 0,
    String? idempotencyKey,
    dynamic preparedPayment,
  }) async {
    // v970: decodificar o bolt11 ANTES de qualquer coisa para ter o
    // paymentHash em TODOS os retornos ? inclusive no timeout de 60s, que e
    // o caso tipico de pagamento travado. Sem o hash, nada fica guardado e o
    // proximo sync nao tem o que conferir (pagava de novo).
    String? hashDoInvoice;
    try {
      final dec = await decodeInvoice(bolt11);
      if (dec != null && dec['success'] == true) {
        hashDoInvoice = dec['invoice']?['paymentHash'] as String?;
      }
    } catch (_) {}

    try {
      // Verificar se é Lightning Address ou LNURL
      final lowerInput = bolt11.toLowerCase();
      final isLnAddress = bolt11.contains('@') && bolt11.contains('.');
      final isLnurl = lowerInput.startsWith('lnurl');

      // Se for LNURL ou Lightning Address, precisa de valor
      if ((isLnAddress || isLnurl) && amountSats == null) {
        return {
          'success': false,
          'error': 'Para Lightning Address/LNURL, informe o valor em sats'
        };
      }

      // Primeiro, decodificar invoice para ver o valor
      int? invoiceAmount;
      try {
        final parsed = await _sdk!.parse(input: bolt11);
        if (parsed is spark.InputType_Bolt11Invoice) {
          // amountMsat é BigInt? e em milisat, converter para sats
          final amountMsat = parsed.field0.amountMsat;
          if (amountMsat != null) {
            invoiceAmount = (amountMsat ~/ BigInt.from(1000)).toInt();
          }
          broLog('📋 Valor da invoice: $invoiceAmount sats');
        } else {
          // Para outros tipos, usa amountSats se fornecido
          broLog(
              '📋 Tipo de input não é BOLT11, usando amountSats se fornecido');
          invoiceAmount = amountSats;
        }
      } catch (e) {
        broLog('⚠️ Não foi possível decodificar invoice: $e');
      }

      // Verificar saldo antes de enviar. Forçar sync primeiro — um saldo
      // desatualizado (ex.: escrow recém-recebido ainda não refletido) causava
      // falso "saldo insuficiente" na liberação.
      try {
        await _sdk!.syncWallet(request: spark.SyncWalletRequest());
      } catch (e) {
        broLog('⚠️ syncWallet antes de pagar falhou (continuando): $e');
      }
      final balanceInfo = await getBalance();
      final currentBalance =
          int.tryParse(balanceInfo?['balance']?.toString() ?? '0') ?? 0;
      // Saldo efetivo = saldo livre + escrow reconhecido para esta liberação.
      final effectiveBalance =
          currentBalance + (escrowCoverSats > 0 ? escrowCoverSats : 0);
      broLog('💰 Saldo atual: $currentBalance sats' +
          (escrowCoverSats > 0
              ? ' (+ escrow $escrowCoverSats = $effectiveBalance efetivo)'
              : ''));

      // Para BOLT11 com valor embutido, preparar primeiro para obter a taxa de rede
      final bool invoiceHasAmount = invoiceAmount != null && invoiceAmount > 0;
      var requiredAmount = amountSats ?? invoiceAmount;
      if (preparedPayment is spark.PrepareSendPaymentResponse) {
        requiredAmount = preparedPayment.amount.toInt() +
            preparedNetworkFeeSats(preparedPayment);
      } else if (invoiceHasAmount) {
        // For fixed BOLT11 invoices without prepared payment, prepare first to get network fee
        final prepareReq = spark.PrepareSendPaymentRequest(
          paymentRequest: spark.PaymentRequest.input(input: bolt11),
          amount: null,
          tokenIdentifier: null,
        );
        final prepareResp = await _sdk!
            .prepareSendPayment(request: prepareReq)
            .timeout(const Duration(seconds: 30),
                onTimeout: () => throw TimeoutException(
                    'Timeout ao preparar pagamento (30s)'));
        requiredAmount =
            prepareResp.amount.toInt() + preparedNetworkFeeSats(prepareResp);
      }
      if (requiredAmount != null && effectiveBalance < requiredAmount) {
        // v876: distinguir "saldo realmente insuficiente" de "não consegui
        // ler o saldo". Antes, uma falha de rede no getBalance virava
        // currentBalance=0 e a mensagem dizia "você tem 0 sats" — confundindo
        // o usuário numa blip de rede (caso 27/11, Orbot em modo VPN).
        // v939: a mensagem diz o valor REAL que falta, incluindo a taxa

        // invoice (57.059) mas o pre-check exige invoice + taxa de rede.
        // A folga entre o que ele tinha e o cobrado era exatamente a taxa
        // da plataforma (2% = 1.108 sats). Se a taxa de rede passasse
        // disso, falhava mesmo com saldo "suficiente".
        //
        final balanceReadFailed = balanceInfo['ok'] == false;
        final errorMsg = balanceReadFailed
            ? 'Não foi possível ler o saldo da carteira agora. '
                'Verifique sua conexão e tente novamente.'
            : 'Saldo insuficiente. Você tem $currentBalance sats mas precisa de '
                '$requiredAmount sats (inclui a taxa de rede). '
                'Faltam ${requiredAmount - currentBalance} sats.';
        _setError(errorMsg);
        broLog('❌ $errorMsg');
        return {
          'success': false,
          'error': errorMsg,
          'errorType': balanceReadFailed
              ? 'BALANCE_UNAVAILABLE'
              : 'INSUFFICIENT_FUNDS',
          'balance': balanceReadFailed ? null : currentBalance,
          'required': requiredAmount,
        };
      }

      // Step 1: Prepare payment
      // Para BOLT11 sem valor embutido (open-amount), passar o amountSats que o usuário digitou.
      // Para BOLT11 com valor embutido, deixar null (SDK deduz do invoice).
      final BigInt? prepareAmount =
          (!invoiceHasAmount && amountSats != null && amountSats > 0)
              ? BigInt.from(amountSats)
              : null;
      if (prepareAmount != null) {
        broLog(
            '📋 Invoice open-amount → enviando amount=$prepareAmount sats ao SDK');
      }
      final prepareReq = spark.PrepareSendPaymentRequest(
        paymentRequest: spark.PaymentRequest.input(input: bolt11),
        amount: prepareAmount,
        tokenIdentifier: null,
      );

      broLog('📤 Preparando pagamento...');
      final prepareResp = preparedPayment is spark.PrepareSendPaymentResponse
          ? preparedPayment
          : await _sdk!.prepareSendPayment(request: prepareReq).timeout(
                const Duration(seconds: 30),
                onTimeout: () => throw TimeoutException(
                    'Timeout ao preparar pagamento (30s)'),
              );
      broLog('✅ Pagamento preparado');
      final preparedTotal =
          prepareResp.amount.toInt() + preparedNetworkFeeSats(prepareResp);
      if (effectiveBalance < preparedTotal) {
        final errorMsg =
            'Saldo insuficiente. Você tem $currentBalance sats mas precisa de $preparedTotal sats incluindo a rede';
        _setError(errorMsg);
        return {
          'success': false,
          'error': errorMsg,
          'errorType': 'INSUFFICIENT_FUNDS',
          'balance': currentBalance,
          'required': preparedTotal,
        };
      }

      // Step 2: Send payment (com timeout de 60s para dar tempo ao roteamento)
      final sendReq = spark.SendPaymentRequest(
        prepareResponse: prepareResp,
        options: null,
        idempotencyKey: idempotencyKey,
      );

      broLog('📤 Enviando pagamento... (aguarde até 60s para roteamento)');
      final resp = await _sdk!.sendPayment(request: sendReq).timeout(
            const Duration(seconds: 60),
            onTimeout: () => throw TimeoutException(
                'Timeout ao enviar pagamento (60s). A transação pode ainda estar em processamento.'),
          );

      broLog('Pagamento enviado!');
      broLog('   Payment ID: ${resp.payment.id}');
      broLog('   Amount: ${resp.payment.amount} sats');
      broLog('   Status: ${resp.payment.status}');

      // v968 [CRITICO]: `sendPayment` devolve o pagamento em `pending` quando
      // o HTLC foi enviado mas o destinatario ainda nao revelou o preimage.
      // Antes o codigo retornava `success: true` SEM olhar o status, e o
      // chamador marcava a ordem como PAGA (ProviderPaymentGuard.markPaid).
      //

      // mas o app gravou "ordem marcada como PAGA" e o AutoPay passou a
      // pular com "anti double-spend". O provedor trabalhou de graca.
      //
      // Agora: `pending` NAO e sucesso. Devolvemos `pending: true` para o
      // chamador saber que o dinheiro esta em transito e NAO marcar como pago.
      String? paymentHash;
      // v823a: o PREIMAGE é a prova criptográfica do pagamento
      // (sha256(preimage) == payment_hash da invoice). Capturar para o
      // atestado de entrega no relay — sem ele, ninguém conseguia provar
      // que o pagamento liquidou (caso 98bc3e84: provedor trabalhou e a
      // gente não conseguia nem verificar a entrega).
      String? preimage;
      if (resp.payment.details is spark.PaymentDetails_Lightning) {
        final htlc = (resp.payment.details as spark.PaymentDetails_Lightning)
            .htlcDetails;
        paymentHash = htlc.paymentHash;
        preimage = htlc.preimage;
      } else if (resp.payment.details is spark.PaymentDetails_Spark) {
        paymentHash = resp.payment.id;
      }
      broLog(
          '🔑 Payment details type: ${resp.payment.details?.runtimeType}, method: ${resp.payment.method}, hash: $paymentHash, preimage: ${preimage != null ? 'capturado' : 'null'}');

      // v968/v969 [CRITICO]: `sendPayment` devolve o pagamento em `pending`
      // quando o HTLC foi enviado mas o destinatario ainda nao revelou o
      // preimage. Antes o codigo retornava `success: true` SEM olhar o
      // status, e o chamador marcava a ordem como PAGA.
      //

      // mas o app gravou "ordem marcada como PAGA" e o AutoPay passou a
      // pular com "anti double-spend". O provedor trabalhou de graca.
      //
      // `pending` NAO e sucesso, mas tambem NAO e falha definitiva: usamos o
      // MESMO contrato de "em transito" que o resto do app ja consome
      // (`mayStillSucceed` + `TIMEOUT_PENDING` + `paymentHash`). Sem isso,
      // a taxa da plataforma e a confirmacao manual buscavam uma invoice
      // NOVA e pagavam em dobro se a primeira liquidasse depois.
      final statusEnviado = resp.payment.status;
      final decisao = BreezProvider.decidirResultadoDoPagamento(
          statusEnviado.name);
      if (!decisao.success) {
        final emTransito = decisao.pending;
        broLog('Pagamento NAO liquidou: status=$statusEnviado '
            '(pending = HTLC em transito, aguardando preimage)');
        return {
          'success': false,
          'pending': emTransito,
          'mayStillSucceed': emTransito,
          'errorType': emTransito ? 'TIMEOUT_PENDING' : null,
          'error': emTransito
              ? 'Pagamento em transito (HTLC enviado, aguardando confirmacao '
                  'do destinatario). NAO pague outra invoice.'
              : 'Pagamento falhou no relay: $statusEnviado',
          'payment': {
            'id': resp.payment.id,
            'amount': resp.payment.amount.toString(),
            'status': statusEnviado.toString(),
            'paymentHash': paymentHash,
            'preimage': preimage,
          },
        };
      }

      // NOTIFICAR callback de pagamento enviado (para reconciliação automática)
      if (onPaymentSent != null) {
        broLog(
            '🎉 Chamando callback onPaymentSent para reconciliação automática');
        onPaymentSent!(
            resp.payment.id, resp.payment.amount.toInt(), paymentHash);
      }

      return {
        'success': true,
        'payment': {
          'id': resp.payment.id,
          'amount': resp.payment.amount.toString(),
          'status': resp.payment.status.toString(),
          'paymentHash': paymentHash,
          'preimage': preimage, // v823a
        },
      };
    } catch (e) {
      String errMsg = e.toString();
      String? errorType;
      bool mayStillSucceed = false;

      // v939: filtro ESTREITADO. Antes era `contains('balance')`,
      // que transformava QUALQUER erro citando "balance" em "saldo
      // insuficiente" — inclusive falhas de rede, de sync e de
      // liquidez que nada tinham a ver com o saldo do usuário.

      // Agora só as formas que o SDK realmente usa para saldo curto.
      if (BreezProvider.isInsufficientFundsError(errMsg)) {
        errMsg = 'Saldo insuficiente para este pagamento';
      } else if (BreezProvider.isTorBlockError(errMsg)) {
        errorType = 'TOR_BLOCKED';
        errMsg =
            'A carteira recusou a conexão pelo Tor/VPN (Orbot). Pause o Orbot só para pagar e tente de novo.';
      } else if (errMsg.contains('TimeoutException') ||
          errMsg.contains('timeout') ||
          errMsg.contains('Timeout')) {
        errorType = 'TIMEOUT_PENDING';
        mayStillSucceed = true;
        errMsg =
            'O pagamento está demorando mais do que o esperado. Verifique se você tem saldo suficiente e se a carteira de destino está online. A transação pode ainda completar em alguns minutos.';
      } else if (errMsg.contains('route') ||
          errMsg.contains('Route') ||
          errMsg.contains('path') ||
          errMsg.contains('Path')) {
        errMsg =
            'Não foi possível encontrar rota para pagamento. Isso pode acontecer se o destino está offline ou sem liquidez.';
      } else if (errMsg.contains('expired') || errMsg.contains('Expired')) {
        errMsg = 'Invoice expirada. Solicite uma nova.';
      } else if (errMsg.contains('unsupported') ||
          errMsg.contains('Unsupported') ||
          errMsg.contains('payment method') ||
          errMsg.contains('PaymentMethod')) {
        errMsg =
            'Tipo de pagamento não suportado. Use uma invoice Lightning (BOLT11) válida que comece com "lnbc" ou "lntb".';
      } else if (errMsg.contains('invalid') || errMsg.contains('Invalid')) {
        final originalErr = e.toString();
        broLog('⚠️ Erro "invalid" original do SDK: $originalErr');
        errMsg =
            'Invoice inválida: ${originalErr.length > 120 ? originalErr.substring(0, 120) : originalErr}';
      } else if (errMsg.contains('parse') || errMsg.contains('Parse')) {
        errMsg =
            'Não foi possível interpretar o código. Use uma invoice Lightning válida.';
      } else if (errMsg.contains('time lock') ||
          errMsg.contains('time_lock') ||
          errMsg.contains('timelock')) {
        errMsg =
            'Fundos temporariamente bloqueados. Aguarde alguns minutos e tente novamente. Se persistir, sincronize a carteira em Configurações.';
      } else if (errMsg.contains('AlreadyExists') ||
          errMsg.contains('preimage request already exists')) {
        // v448: Spark SDK retorna AlreadyExists quando o pagamento já foi feito/tentado
        // Tratar como "already paid" para que o fluxo de confirmação reconheça
        errMsg = 'Invoice already paid (AlreadyExists)';
      } else if (errMsg.contains('sparkError') || errMsg.contains('SdkError')) {
        // v519: NÃO mascarar o erro — devolver uma string com detalhe para o usuário
        // poder reportar o problema real. "Erro na rede Lightning" genérico escondia
        // a causa (ex: route not found, no liquidity, peer offline, etc).
        final orig = e.toString();
        // Extrair parte relevante: procurar após "generic(" ou "field0:" ou similar
        String snippet = orig;
        final fieldMatch = RegExp(r'field0:\s*([^)]+)').firstMatch(orig);
        if (fieldMatch != null) {
          snippet = fieldMatch.group(1)!.trim();
        } else if (orig.length > 200) {
          snippet = orig.substring(0, 200);
        }
        errMsg = 'Falha Spark SDK: $snippet';
      }

      _setError(errMsg);
      broLog('❌ Erro ao pagar: $errMsg');
      broLog('   Erro original: ${e.toString()}');
      return {
        'success': false,
        'error': errMsg,
        'originalError': e.toString(),
        'errorType': errorType,
        'mayStillSucceed': mayStillSucceed,
        // v970: hash sempre presente, mesmo em timeout/erro. Sem ele o
        // proximo sync nao tem o que conferir e paga de novo.
        'payment': {'paymentHash': hashDoInvoice},
      };
    }
  }

  /// Decode a Lightning invoice to get details before paying
  Future<Map<String, dynamic>?> decodeInvoice(String bolt11) async {
    if (!_isInitialized || _sdk == null) {
      return {'success': false, 'error': 'SDK n�o inicializado'};
    }

    try {
      final parsed = await _sdk!.parse(input: bolt11);

      if (parsed is spark.InputType_Bolt11Invoice) {
        final invoice = parsed.field0;
        return {
          'success': true,
          'invoice': {
            'bolt11': bolt11,
            'paymentHash': invoice.paymentHash,
            'description': invoice.description,
            'amountSats': invoice.amountMsat != null
                ? (invoice.amountMsat! ~/ BigInt.from(1000)).toString()
                : null,
            'amountMsat': invoice.amountMsat?.toString(),
            'expiry': invoice.expiry.toString(),
            // v622: timestamp de criação (segundos epoch) p/ detectar invoice expirado
            // no auto-pagamento e evitar retentar invoice vencido (bug da carol).
            'timestamp': invoice.timestamp.toString(),
            'payeePubkey': invoice.payeePubkey,
          },
        };
      }

      return {'success': false, 'error': 'Invoice inv�lida'};
    } catch (e) {
      return {'success': false, 'error': 'Erro ao decodificar invoice: $e'};
    }
  }

  /// List payment history with full details
  /// v979: `true` quando a ULTIMA chamada de [listPayments] conseguiu
  /// falar com o SDK. `false` = erro ou SDK nao inicializado.
  ///
  /// ## Por que existe
  ///
  /// `listPayments()` devolve `[]` tanto para "carteira vazia" quanto para
  /// "SDK nao inicializado" e "erro de rede". Quem decide dinheiro precisa
  /// distinguir: lista vazia por erro NAO significa "nada foi pago".
  /// v981: listagem COMPLETA para reconciliacao de dinheiro.
  ///
  /// ## Por que existe
  ///
  /// `listPayments()` usa `limit: 1000`. Comprador com mais de 1000
  /// pagamentos: a ordem antiga some da lista, a tentativa local existe e a
  /// decisao vira `pagarDeNovo` ? pagamento em dobro.
  ///
  /// Aqui: sync + `ListPaymentsRequest()` SEM limite (mesmo padrao do
  /// `checkPaymentStatus`), sem mexer na listagem da carteira.
  ///
  /// Devolve `null` quando o historico NAO e confiavel (SDK fora, erro).
  /// Lista vazia por erro nao pode virar "nada foi pago".
  Future<List<Map<String, dynamic>>?> listarHistoricoCompleto() async {
    if (!_isInitialized || _sdk == null) {
      broLog('listarHistoricoCompleto: SDK nao inicializado');
      return null;
    }
    try {
      await _sdk!.syncWallet(request: spark.SyncWalletRequest());
      final resp = await _sdk!.listPayments(
        request: spark.ListPaymentsRequest(),
      );
      final out = <Map<String, dynamic>>[];
      for (final p in resp.payments) {
        String? paymentHash;
        String? description;
        String? preimage;
        if (p.details is spark.PaymentDetails_Lightning) {
          final d = p.details as spark.PaymentDetails_Lightning;
          paymentHash = d.htlcDetails.paymentHash;
          description = d.description;
          preimage = d.htlcDetails.preimage;
        } else if (p.details is spark.PaymentDetails_Spark) {
          final d = p.details as spark.PaymentDetails_Spark;
          description = d.invoiceDetails?.description;
          paymentHash = p.id;
        }
        out.add({
          'type': p.paymentType.toString().contains('receive')
              ? 'received'
              : 'sent',
          'status': p.status.name,
          'amountSats': p.amount.toInt(),
          'paymentHash': paymentHash,
          'description': description ?? '',
          'preimage': preimage,
        });
      }
      return out;
    } catch (e) {
      broLog('listarHistoricoCompleto falhou: $e');
      return null;
    }
  }

  /// v980: sincroniza a carteira antes de listar, para o historico nao vir
  /// cortado. `listPayments` sozinho nao faz sync.
  Future<void> syncWalletForReconcile() async {
    if (!_isInitialized || _sdk == null) return;
    try {
      await _sdk!.syncWallet(request: spark.SyncWalletRequest());
    } catch (_) {}
  }

  bool _lastListPaymentsOk = false;
  bool get lastListPaymentsOk => _lastListPaymentsOk;

  Future<List<Map<String, dynamic>>> listPayments() async {
    if (!_isInitialized || _sdk == null) {
      broLog('listPayments: SDK nao inicializado');
      _lastListPaymentsOk = false;
      return [];
    }

    try {
      broLog('📋 Buscando histórico de pagamentos...');
      final resp = await _sdk!.listPayments(
        request: spark.ListPaymentsRequest(limit: 1000),
      );

      broLog('📋 Total de pagamentos no SDK: ${resp.payments.length}');

      // v625: contagem sem log por-pagamento (evita ~470 broLog/ciclo → jank).
      int sparkCount = 0;
      int lightningCount = 0;
      int otherCount = 0;
      for (final p in resp.payments) {
        if (p.details is spark.PaymentDetails_Lightning) {
          lightningCount++;
        } else if (p.details is spark.PaymentDetails_Spark) {
          sparkCount++;
        } else {
          otherCount++;
        }
      }
      broLog(
          '📊 Payment types: Lightning=$lightningCount, Spark=$sparkCount, Other=$otherCount');

      final result = resp.payments.map((payment) {
        String? paymentHash;
        String? description;
        DateTime? timestamp;

        // Extrair timestamp do pagamento (se disponível)
        // O SDK pode retornar timestamp como BigInt (segundos desde epoch)
        try {
          if (payment.timestamp != null) {
            // timestamp é BigInt, converter para int em segundos
            final timestampSecs = payment.timestamp!.toInt();
            timestamp =
                DateTime.fromMillisecondsSinceEpoch(timestampSecs * 1000);
          }
        } catch (e) {
          broLog('⚠️ Erro ao converter timestamp: $e');
        }

        // Extrair detalhes específicos por tipo
        bool internalConversion = false;
        String? preimage; // v823a: prova criptográfica quando liquidado
        // v874: RASTREABILIDADE — guardar TODOS os identificadores que o SDK
        // expõe, para cruzar com o extrato do destinatário.
        //   sparkId  = payment.id (id interno Spark)
        //   htlcHash = hash do HTLC (o que o SDK chama de paymentHash)
        //   invoice  = bolt11 (contém o payment_hash REAL da invoice)
        // Sem isso é impossível provar de onde veio um recebimento: o hash
        // que o Spark devolve NÃO é o mesmo que o destinatário vê no extrato
        // (caso 26/11: 8 taxas de 1 sat, 0 hashes em comum com a coinos).
        final String? sparkId = payment.id;
        String? invoiceBolt11;
        if (payment.details is spark.PaymentDetails_Lightning) {
          final details = payment.details as spark.PaymentDetails_Lightning;
          paymentHash = details.htlcDetails.paymentHash;
          description = details.description;
          preimage = details.htlcDetails.preimage;
          try {
            invoiceBolt11 = details.invoice;
          } catch (_) {}
        } else if (payment.details is spark.PaymentDetails_Spark) {
          final details = payment.details as spark.PaymentDetails_Spark;
          description = details.invoiceDetails?.description;
          // Spark payments don't have htlcDetails on all SDK versions
          paymentHash = payment.id;
          // v719: conversão interna da Spark (consolidação/stable balance) —
          // NÃO é transação do usuário e não mexe no saldo. Aparecia como
          // "Recebido +197.950.000 sats" fantasma (email de usuário 06/11).
          internalConversion = details.conversionInfo != null;
        }

        // Determinar direção (recebido ou enviado)
        final paymentTypeStr = payment.paymentType.toString().toLowerCase();
        final isReceived = paymentTypeStr.contains('receive');

        // amount é BigInt no SDK
        final amountSats = payment.amount.toInt();

        // v630: taxa real de rede/roteamento cobrada pela rede Lightning/Spark
        // (não é taxa do Bro). Exposta para o detalhamento de taxas na carteira.
        int? feeSats;
        try {
          feeSats = payment.fees.toInt();
        } catch (_) {
          feeSats = null;
        }

        return {
          'id': payment.id,
          'paymentType': payment.paymentType.toString(),
          'method': payment.method
              .toString(), // v673: lightning/spark/deposit/withdraw — rótulo correto na carteira
          'type': isReceived ? 'received' : 'sent',
          'direction': isReceived ? 'incoming' : 'outgoing',
          'status': payment.status.toString(),
          'amount': amountSats,
          'amountSats': amountSats,
          'fees': feeSats,
          'paymentHash': paymentHash,
          // v874: identificadores para cruzamento com o extrato do destino
          'sparkId': sparkId,
          'invoice': invoiceBolt11,
          'description': description ?? '', // NOVO: Incluir descrição
          'preimage':
              preimage, // v823a: atestado de entrega (liquidação tardia)
          'internalConversion':
              internalConversion, // v719: filtro de consolidação Spark
          'timestamp': timestamp,
          'createdAt': timestamp,
        };
      }).toList();

      // v869: RASTREABILIDADE — dump dos ENVIOS das últimas 48h com hash.
      // Sem isso é impossível provar de onde veio um recebimento no extrato
      // do destinatário (caso 26/11: 8 taxas de 1 sat sem origem). Formato
      // estável para grep: [PAY-TRACE] <iso> <sats> <hash> <desc>
      // v872: 'timestamp' no mapa e DateTime (nao int). Helper tolerante.
      int tsMsOf(Map<String, dynamic> p) {
        final v = p['timestamp'];
        if (v is DateTime) return v.millisecondsSinceEpoch;
        if (v is num) return v.toInt();
        return 0;
      }

      try {
        final cutoff = DateTime.now().subtract(const Duration(hours: 48));
        final recentSent = result.where((p) {
          if (p['direction'] != 'outgoing') return false;
          final ms = tsMsOf(p);
          if (ms <= 0) return false;
          return DateTime.fromMillisecondsSinceEpoch(ms).isAfter(cutoff);
        }).toList();
        // Diagnostico: contar por direcao para validar o filtro
        final outCount = result.where((p) => p['direction'] == 'outgoing').length;
        final inCount = result.where((p) => p['direction'] == 'incoming').length;
        final otherDir = result.length - outCount - inCount;
        broLog('[PAY-TRACE] total=${result.length} outgoing=$outCount incoming=$inCount other=$otherDir');
        // Diagnostico: os 5 envios mais recentes (qualquer data).
        // ATENCAO: 'timestamp' no mapa e int (ms epoch) ? ver montagem acima.
        final allOut = result.where((p) => p['direction'] == 'outgoing').toList();
        allOut.sort((a, b) => tsMsOf(b).compareTo(tsMsOf(a)));
        for (final p in allOut.take(5)) {
          final dt = DateTime.fromMillisecondsSinceEpoch(tsMsOf(p));
          broLog('[PAY-TRACE] RECENTE ${dt.toIso8601String()} ${p['amountSats']} sats hash=${p['paymentHash'] ?? "?"}');
        }
        broLog('[PAY-TRACE] ${recentSent.length} envios nas ultimas 48h');
        for (final p in recentSent) {
          final dt = DateTime.fromMillisecondsSinceEpoch(tsMsOf(p));
          // v874: linha completa para cruzar com o extrato do destinatario.
          // invoiceHash = payment_hash extraido do bolt11 (o que o destino ve).
          String invHash = '?';
          final inv = p['invoice'] as String?;
          if (inv != null && inv.isNotEmpty) {
            try {
              final dec = await decodeInvoice(inv);
              invHash = dec?['invoice']?['paymentHash'] as String? ?? '?';
            } catch (_) {}
          }
          // v874: preimage e a UNICA chave que o destinatario tambem ve.
          // A coinos expoe sha256(preimage) como 'ref' do recebimento, e o
          // paymentHash da invoice e exatamente esse sha256. Sem o preimage
          // nao da para provar de onde veio um recebimento.
          final pre = p['preimage'] as String?;
          broLog('[PAY-TRACE] ${dt.toIso8601String()} ${p['amountSats']} sats '
              'status=${p['status']} fees=${p['fees']} '
              'sparkId=${p['sparkId'] ?? "?"} htlc=${p['paymentHash'] ?? "?"} '
              'invoiceHash=$invHash preimage=${pre ?? "?"} '
              'desc="${p['description'] ?? ""}"');
        }
        // v989: recebimentos das últimas 48h, para cruzar com envio falhado.
        for (final p in result) {
          if (p['direction'] != 'incoming') continue;
          final ms = tsMsOf(p);
          if (ms <= 0) continue;
          final dt = DateTime.fromMillisecondsSinceEpoch(ms);
          if (!dt.isAfter(cutoff)) continue;
          broLog('[PAY-TRACE] RECEBIDO ${dt.toIso8601String()} '
              '${p['amountSats']} sats status=${p['status']} '
              'method=${p['method']} internal=${p['internalConversion']} '
              'sparkId=${p['sparkId'] ?? "?"} hash=${p['paymentHash'] ?? "?"} '
              'desc="${p['description'] ?? ""}"');
        }
      } catch (e) {
        broLog('[PAY-TRACE] ERRO no dump: $e');
      }

      _lastListPaymentsOk = true;
      return result;
    } catch (e) {
      broLog('Erro ao listar pagamentos: $e');
      _lastListPaymentsOk = false;
      return [];
    }
  }

  /// Get node information
  Future<Map<String, dynamic>?> getNodeInfo() async {
    if (!_isInitialized || _sdk == null) {
      return null;
    }

    try {
      final info = await _sdk!.getInfo(request: spark.GetInfoRequest());
      return {
        'balanceSats': info.balanceSats.toString(),
      };
    } catch (e) {
      broLog('? Erro ao obter info do n�: $e');
      return null;
    }
  }

  /// Compatibility methods for existing screens
  Future<void> refresh() async {
    if (_isInitialized && _sdk != null) {
      await getBalance();
    }
  }

  Future<void> refreshBalance() async => refresh();

  Future<Map<String, dynamic>?> createBitcoinAddress(
      {String? description}) async {
    return createOnchainAddress();
  }

  Future<Map<String, dynamic>> checkAddressStatus(String address) async {
    // TODO: Implement address monitoring via SDK events
    return {'received': false, 'amount': 0};
  }

  /// Diagnóstico completo do SDK para debug
  Future<Map<String, dynamic>> getFullDiagnostics() async {
    final diagnostics = <String, dynamic>{
      'timestamp': DateTime.now().toIso8601String(),
      'isInitialized': _isInitialized,
      'isLoading': _isLoading,
      'sdkAvailable': _sdk != null,
      'isNewWallet': _isNewWallet,
      'seedRecoveryNeeded': _seedRecoveryNeeded,
    };

    try {
      // Seed info (apenas tamanho, não expor!)
      final pubkey = await StorageService().getNostrPublicKey();
      diagnostics['nostrPubkey'] = pubkey?.substring(0, 16) ?? 'null';

      final seed = await StorageService().getBreezMnemonic();
      diagnostics['seedWordCount'] = seed?.split(' ').length ?? 0;
      diagnostics['seedFirst2Words'] =
          seed != null ? '${seed.split(' ')[0]} ${seed.split(' ')[1]}' : 'null';

      // Storage dir
      final appDir = await getApplicationDocumentsDirectory();
      final userDirSuffix = pubkey != null ? '_${pubkey.substring(0, 8)}' : '';
      final storageDir = '${appDir.path}/${AppConfig.breezDirPrefix}$userDirSuffix';
      diagnostics['storageDir'] = storageDir;

      // Verificar se diretório existe
      final dir = Directory(storageDir);
      diagnostics['storageDirExists'] = await dir.exists();

      if (_sdk != null) {
        // Sync primeiro
        await _sdk!.syncWallet(request: spark.SyncWalletRequest());

        // Info do SDK
        final info = await _sdk!.getInfo(request: spark.GetInfoRequest());
        diagnostics['balanceSats'] = info.balanceSats.toInt();

        // Pagamentos (resp.payments é a lista)
        final resp = await _sdk!.listPayments(
          request: spark.ListPaymentsRequest(
            limit: 50,
          ),
        );
        final paymentsList = resp.payments;
        diagnostics['totalPayments'] = paymentsList.length;

        // Listar últimos 5 pagamentos
        final paymentList = <Map<String, dynamic>>[];
        for (var i = 0; i < paymentsList.length && i < 5; i++) {
          final p = paymentsList[i];
          paymentList.add({
            'id': p.id.substring(0, 16),
            'amount': p.amount.toInt(),
            'status': p.status.toString(),
          });
        }
        diagnostics['recentPayments'] = paymentList;
      }
    } catch (e) {
      diagnostics['error'] = e.toString();
    }

    broLog('🔍 DIAGNÓSTICO COMPLETO:');
    diagnostics.forEach((k, v) => broLog('   $k: $v'));

    return diagnostics;
  }

  /// Disconnect SDK
  Future<void> disconnect() async {
    if (_sdk != null) {
      await _eventsSub?.cancel();
      _eventsSub = null;
      await _sdk!.disconnect();
      _sdk = null;
      _isInitialized = false;
      _mnemonic = null;
      notifyListeners();
      broLog('🔌 Breez SDK desconectado');
    }
  }

  @override
  void dispose() {
    disconnect();
    super.dispose();
  }
}
