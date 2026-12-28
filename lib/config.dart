/// Configuracao centralizada do Bro App
///
/// Secrets são carregados via --dart-define-from-file=env.json
/// Veja env.example.json para as variáveis necessárias.
///
/// Build local:  flutter run --dart-define-from-file=env.json
/// Build CI:     gerado automaticamente pelo script pre-build
///
class AppConfig {
  // ============================================
  // MODO DE DESENVOLVIMENTO
  // ============================================
  // ⚠️ SEGURANÇA: Em produção, ambos DEVEM ser FALSE!
  //
  // Para desenvolvimento local, crie um arquivo config_dev.dart
  // e faça override dessas constantes
  // ============================================

  /// Modo de teste - usa dados mockados, sem backend real
  /// ⚠️ PRODUÇÃO: DEVE SER FALSE
  static const bool testMode = false; // DESATIVADO para teste de garantias

  /// Permite provedores sem garantia depositada
  /// ⚠️ PRODUÇÃO: DEVE SER FALSE
  static const bool providerTestMode =
      false; // DESATIVADO - corrigir persistência!

  // ============================================
  // BACKEND API
  // ============================================

  // ============================================
  // AMBIENTE DE TESTE LOCAL (Opção C)
  // ============================================
  // Build de teste aponta para o PC (relay Docker + backend local).
  // NUNCA ligar em build de produção: `TEST_ENV` só é definido no
  // comando de build de teste (`--dart-define=TEST_ENV=true`).
  //
  // Com TEST_ENV=true:
  //   - relays = só o relay local (nenhum relay público é tocado)
  //   - backend = backend local (nenhum push real é enviado)
  //   - storage = prefixo "test_" (não colide com dados de produção)
  static const bool testEnv = bool.fromEnvironment('TEST_ENV');

  /// Relay Nostr local (ex: ws://192.168.1.6:7999)
  static const String testRelayUrl =
      String.fromEnvironment('TEST_RELAY_URL', defaultValue: '');

  /// Backend local (ex: http://192.168.1.6:3999)
  static const String testBackendUrl =
      String.fromEnvironment('TEST_BACKEND_URL', defaultValue: '');

  /// URL do backend — HARDCODED para evitar bugs de env var mal-configurada.
  /// v538: logs da Carol provaram que Codemagic estava injetando
  /// http://10.0.2.2:3002 (emulador Android) via $BACKEND_URL. Agora eh
  /// sempre https://api.brostr.app em release.
  ///
  /// Para desenvolvimento local, edite este arquivo localmente (nao commite).
  static const String defaultBackendUrl = testEnv && testBackendUrl != ''
      ? testBackendUrl
      : 'https://api.brostr.app';

  // ============================================
  // RELAYS NOSTR
  // ============================================
  // Fonte única de verdade. Antes cada serviço tinha a sua cópia da lista
  // (7 lugares), e um override de teste teria que ser repetido em todos.
  //
  // Em TEST_ENV=true TODAS as listas viram só o relay local — nenhum relay
  // público é tocado (nem para leitura).

  /// Relays das ordens (kind 30078-30081). Espelhado em
  /// NostrOrderService._relaysPadrao, OrderRealtimeService._relays,
  /// background_notification_service._relays e RelayService.orderRelays.
  static const List<String> _prodOrderRelays = [
    'wss://apexcord.duckdns.org',
    'wss://bro-relay2.fly.dev',
    'wss://relay.primal.net',
    'wss://relay.damus.io',
    'wss://nos.lol',
  ];

  /// Relays de fallback (leitura de emergência quando os principais falham).
  static const List<String> _prodFallbackRelays = [
    'wss://relay.nostr.band',
    'wss://nostr.mom',
  ];

  /// Relays de perfil (kind 0) e da tela de gestão de relays.
  static const List<String> _prodProfileRelays = [
    'wss://apexcord.duckdns.org',
    'wss://bro-relay2.fly.dev',
    'wss://relay.primal.net',
    'wss://relay.damus.io',
    'wss://relay.nostr.band',
    'wss://nos.lol',
    'wss://relay.snort.social',
    'wss://nostr.wine',
  ];

  /// Relays padrão legados (RelayService.defaultRelays).
  static const List<String> _prodDefaultRelays = [
    'wss://relay.damus.io',
    'wss://relay.nostr.band',
    'wss://nos.lol',
    'wss://relay.snort.social',
    'wss://nostr.wine',
    'wss://relay.primal.net',
  ];

  static List<String> get orderRelays =>
      testEnv && testRelayUrl != '' ? [testRelayUrl] : _prodOrderRelays;

  static List<String> get fallbackRelays =>
      testEnv && testRelayUrl != '' ? const [] : _prodFallbackRelays;

  static List<String> get profileRelays =>
      testEnv && testRelayUrl != '' ? [testRelayUrl] : _prodProfileRelays;

  static List<String> get defaultRelays =>
      testEnv && testRelayUrl != '' ? [testRelayUrl] : _prodDefaultRelays;

  /// Prefixo das chaves de SharedPreferences. Em TEST_ENV os dados de teste
  /// ficam separados dos dados de produção no mesmo aparelho.
  static String get prefsPrefix => testEnv ? 'test_' : '';

  /// Prefixo do diretório da carteira Breez. Em TEST_ENV a carteira de teste
  /// fica em `breez_spark_test_<pubkey8>` — nunca colide com a de produção.
  static String get breezDirPrefix => testEnv ? 'breez_spark_test' : 'breez_spark';

  // ============================================
  // BREEZ SDK (Lightning Network)
  // ============================================

  /// API Key do Breez SDK — definido via env.json (BREEZ_API_KEY)
  /// Obtenha seu certificado em https://breez.technology
  static const String breezApiKey = String.fromEnvironment('BREEZ_API_KEY');

  // ============================================
  // APP INFO
  // ============================================

  static const String appName = 'Bro';
  static const String appVersion = '1.0.0';
  static const int buildNumber = 1;

  /// Bundle ID para iOS
  static const String iosBundleId = 'app.bro.mobile';

  /// Package name para Android
  static const String androidPackage = 'app.bro.mobile';

  // ============================================
  // ADMIN / MEDIAÇÃO
  // ============================================

  /// Pubkey hex do admin/mediador da plataforma
  /// Definido via env.json (ADMIN_PUBKEY)
  static const String adminPubkey =
      String.fromEnvironment('ADMIN_PUBKEY', defaultValue: '');

  // ADMIN_PRIVKEY removido por segurança — a chave privada do admin
  // agora é obtida via login Nostr (orderProvider.nostrPrivateKey)

  // ============================================
  // NETWORK (Bitcoin)
  // ============================================

  /// true = MAINNET (Bitcoin real), false = TESTNET
  static const bool useMainnet = true;

  // ============================================
  // FEATURES
  // ============================================

  static const bool enableProviderMode = true;
  static const bool enableNotifications = true;
  static const bool enableClassifieds = true;
  static const bool enableChat = true;

  // ============================================
  // TAXAS E LIMITES
  // ============================================

  /// Taxa do provedor Bro (3% - vai para a carteira Lightning do Bro)
  static const double providerFeePercent = 0.03;

  /// Taxa da plataforma (2% - vai para manutenção da plataforma)
  static const double platformFeePercent = 0.02;

  /// Taxa total cobrada do usuário (5%)
  static const double totalFeePercent = providerFeePercent + platformFeePercent;

  /// v952: tolerância de validação da invoice do provedor.
  ///
  /// `order_status_screen` e `main.dart` aceitam invoice até
  /// `expectedWithFee * invoiceToleranceFactor`. O `committedSats` precisa
  /// travar pelo menos esse valor, senão o comprador gasta a diferença em
  /// outra ordem e o pagamento ao Bro falha no pré-check.
  ///
  /// Fonte única: se a tolerância mudar, muda aqui e nos dois validadores.
  static const double invoiceToleranceFactor = 1.03;

  /// v952: piso fixo da reserva para a taxa de rede.
  ///
  /// A taxa Lightning tem componente fixo. Numa ordem de R$ 10 (~2.300
  /// sats) o percentual sozinho não cobre. 250 sats cobre a taxa fixa das
  /// ordens pequenas; para ordens grandes o percentual domina.
  static const int networkFeeReserveFloorSats = 250;

  /// v952: reserva percentual para a taxa de rede (1% do teto).
  ///
  /// Cobre ordens grandes onde o piso fixo é irrelevante. Calibrar com a
  /// taxa real (`Payment.fees`) de 5-10 pagamentos de tamanhos diferentes.
  static const double networkFeeReservePercent = 0.01;

  /// v1008 [D7]: piso da reserva de rede da TAXA da plataforma.
  ///
  /// A taxa da ordem (2%) é um segundo pagamento Lightning, com taxa de rede
  /// própria. Sem reservar esse custo, o comprador confirma a ordem com o
  /// saldo exato da invoice e a taxa falha por saldo insuficiente (medido em
  /// 15/12: taxa de 2 sats, rede de 3 sats, saldo 2). O piso de 250 sats do
  /// pagamento principal é grande demais para uma taxa de 1-2 sats; 10 sats
  /// cobre a rede observada (3-4 sats) com margem.
  static const int feeNetworkReserveFloorSats = 10;

  /// Endereço Lightning da plataforma para receber taxas (2%)
  /// Definido via env.json (PLATFORM_LIGHTNING_ADDRESS)
  static const String platformLightningAddress = String.fromEnvironment(
    'PLATFORM_LIGHTNING_ADDRESS',
  );

  /// v781 (H3): allowlist de pubkeys de coordinators HOMOLOGADOS. O anuncio
  /// kind 30082 tem assinatura verificada, mas ASSINATURA NAO E IDENTIDADE:
  /// qualquer key pode anunciar 'bro-coordinator' com LN address propria e
  /// receber as taxas da plataforma. So pubkey desta lista pode rotear taxa;
  /// fora da lista, o roteamento cai no endereco fixo da plataforma
  /// (platformLightningAddress). Homologar = adicionar aqui (commit auditado).
  static const Set<String> approvedCoordinatorPubkeys = {
    // Apex Cord - UNICO coordinator Bro da operacao. Em 18/12/2025 havia
    // exatamente 1 anuncio bro-coordinator valido nos relays permanentes
    // (verificado pelo agente revisor); este era ele. Se um coordinator
    // novo entrar (ex.: 'PC antigo'), adicionar aqui com commit auditado.
    '1cbaf4c76fcb2906d989635ced23da7c0c25f0ad7e07d66b8510234f364560fe',
  };

  /// vSEC: validação de formato do Lightning Address (LUD-16 user@dominio).
  /// Antes só checávamos isNotEmpty — um valor malformado no env.json fazia
  /// o envio de taxa falhar em RUNTIME (e em silêncio p/ o usuário). Use este
  /// getter nos caminhos de envio de taxa em vez de isNotEmpty.
  static bool get isPlatformLightningAddressValid {
    if (platformLightningAddress.isEmpty) return false;
    // Lightning Address clássico (user@domain.tld) OU domínio puro (LUD-06)
    final lnAddr = RegExp(r'^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$');
    final bareDomain = RegExp(r'^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$');
    // Também aceitar LNURL bech32 (lnurl1...) como destino válido
    final lnurl = RegExp(r'^[lL][nN][uU][rR][lL]1[02-9ac-hj-np-z]+$');
    return lnAddr.hasMatch(platformLightningAddress) ||
        bareDomain.hasMatch(platformLightningAddress) ||
        lnurl.hasMatch(platformLightningAddress);
  }

  /// Taxa BRIX (0,5%, mínimo 1 sat — somente em envios confirmados)
  static const double brixFeePercent = 0.005;

  /// Limite minimo em sats
  static const int minPaymentSats = 1000;

  /// Limite maximo em sats (1M = ~R\ em dez/2025)
  static const int maxPaymentSats = 1000000;

  // ============================================
  // TIMEOUTS
  // ============================================

  static const int apiTimeoutSeconds = 30;
  static const int invoiceExpirySeconds = 3600; // 1 hora
  static const int orderExpiryHours = 24;

  // ============================================
  // HELPERS
  // ============================================

  /// Retorna true se esta em modo de desenvolvimento
  static bool get isDevelopment => testMode || providerTestMode;

  /// Retorna true se esta pronto para producao
  static bool get isProduction => !testMode && !providerTestMode;
}
