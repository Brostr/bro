import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_socks_proxy/socks_proxy.dart';

import 'log_utils.dart';
import 'storage_service.dart';

/// v857 — Tor REAL (não só o toggle da interface).
///
/// ## Como funciona
///
/// O app NÃO embute um nó Tor (isso exigiria `tor` nativo + binários por ABI,
/// ~15 MB, e não roda em iOS sem jailbreak). O caminho correto e usado por
/// carteiras sérias é falar SOCKS5 com um daemon Tor local:
///
/// - **Android:** Orbot expõe SOCKS5 em `127.0.0.1:9050`.
/// - **iOS:** Orbot (App Store) expõe SOCKS5 em `127.0.0.1:39050`.
/// - **Desktop:** `tor` do sistema em `127.0.0.1:9050`.
///
/// `SocksProxy.initProxy` instala um `HttpOverrides` global, então TODO
/// `HttpClient` criado depois disso (Dio, `package:http`, WebSocket do
/// `dart:io`) passa pelo proxy. Isso cobre relays Nostr, API do Bro, BRIX e
/// o servidor de preço — sem tocar em cada call site.
///
/// ## Limitação honesta
///
/// `WebSocketChannel.connect` do `package:web_socket_channel` usa
/// `WebSocket.connect` do `dart:io`, que respeita `HttpOverrides`. Já o
/// `IOWebSocketChannel` com `HttpClient` explícito também. O que NÃO passa é
/// tráfego nativo do SDK Breez/Spark (Rust) — esse continua direto. A tela de
/// privacidade diz isso ao usuário em vez de prometer anonimato total.
class TorService {
  TorService._();
  static final TorService instance = TorService._();

  static const int _androidPort = 9050;
  static const int _iosPort = 39050;
  static const int _desktopPort = 9050;

  bool _enabled = false;
  bool _active = false;
  String? _lastError;

  /// v1003: a rota do proxy (HttpOverrides) entrou no boot, antes do
  /// primeiro cliente HTTP. Cliente criado antes dela (o WebSocket dos
  /// relays, os Dio dos serviços) nunca muda de rota sem reiniciar o app.
  bool _rotaNoBoot = false;

  /// true quando o proxy está instalado E o daemon respondeu.
  bool get isActive => _active;

  /// true quando o usuário ligou o Tor (independente de o daemon responder).
  bool get isEnabled => _enabled;

  /// v1003: Tor ligado com o app aberto (Android). Os clientes que já
  /// existiam (relays, API) seguem diretos até o app ser reaberto.
  bool get precisaReiniciar => _enabled && !modoVpn && !_rotaNoBoot;

  /// v1003: o tráfego do app está de fato saindo pelo Tor.
  bool get protegendo => _enabled && _active && !precisaReiniciar;

  /// v1003: tempos de leitura dos relays com folga de Tor. No iPhone a
  /// verificação do Orbot VPN roda em segundo plano no boot (até ~25 s);
  /// enquanto isso o tráfego já sai pela VPN se o Orbot estiver ligado, e os
  /// tempos curtos cortavam as leituras do primeiro sync (v906/v935).
  bool get usarTemposDoTor =>
      _active || (_enabled && modoVpn && _probeVpnEmAndamento != null);

  String? get lastError => _lastError;

  @visibleForTesting
  static int? portaForTest;

  int get _port {
    final teste = portaForTest;
    if (teste != null) return teste;
    if (kIsWeb) return _desktopPort;
    if (Platform.isAndroid) return _androidPort;
    if (Platform.isIOS) return _iosPort;
    return _desktopPort;
  }

  @visibleForTesting
  void debugResetForV1003() {
    _enabled = false;
    _active = false;
    _lastError = null;
    _rotaNoBoot = false;
    _probeVpnEmAndamento = null;
  }

  String get proxySpec => 'SOCKS5 127.0.0.1:$_port';

  // v994: o Orbot iOS so funciona como VPN, com porta SOCKS automatica e
  // interna (socksPort = "auto"): nao ha proxy para instalar no app. O Tor
  // e confirmado perguntando ao Tor Project se o trafego sai por ele.
  bool get modoVpn => modoVpnForTest ?? (!kIsWeb && Platform.isIOS);

  @visibleForTesting
  static bool? modoVpnForTest;

  @visibleForTesting
  static Future<bool> Function()? torViaVpnForTest;

  /// v1003: uma verificação por vez. A do boot e a da HomeScreen
  /// (`_checkTorSemDaemon`) saíam juntas: duas consultas ao Tor Project.
  Future<bool>? _probeVpnEmAndamento;

  Future<bool> _probeVpn() =>
      _probeVpnEmAndamento ??= _fazerProbeVpn()
          .whenComplete(() => _probeVpnEmAndamento = null);

  /// v1003: espera a verificação do Orbot VPN que estiver em andamento.
  Future<void> aguardarVerificacao() async {
    final emAndamento = _probeVpnEmAndamento;
    if (emAndamento != null) await emAndamento;
  }

  Future<bool> _fazerProbeVpn() async {
    try {
      final ok = await (torViaVpnForTest ?? _trafegoSaiPeloTor)();
      _active = ok;
      _lastError = ok ? null : 'Orbot nao conectado (trafego fora do Tor)';
      broLog(ok
          ? 'Tor: trafego saindo pelo Tor (Orbot VPN)'
          : 'Tor: trafego NAO esta saindo pelo Tor (Orbot VPN desligado?)');
      return ok;
    } catch (e) {
      _active = false;
      _lastError = 'Nao foi possivel confirmar o Tor: $e';
      broLog('Tor: falha ao confirmar o Orbot VPN ($e)');
      return false;
    }
  }

  static Future<bool> _trafegoSaiPeloTor() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    try {
      final req = await client.getUrl(Uri.parse('https://check.torproject.org/api/ip'));
      final resp = await req.close().timeout(const Duration(seconds: 15));
      final corpo = await resp.transform(utf8.decoder).join();
      final json = jsonDecode(corpo);
      return json is Map && json['IsTor'] == true;
    } finally {
      client.close(force: true);
    }
  }

  /// Chamado no boot, ANTES de qualquer cliente HTTP ser criado.
  ///
  /// Se o usuário ligou o Tor, instala o proxy imediatamente (mesmo que o
  /// daemon ainda não esteja de pé — o `HttpOverrides` precisa existir antes
  /// do primeiro `HttpClient`). A verificação de alcance roda em background.
  Future<void> initialize() async {
    try {
      final storage = StorageService();
      _enabled = await storage.getTorEnabled();
      if (!_enabled) {
        broLog('🧅 Tor: desligado pelo usuário');
        return;
      }
      // v1003: no iPhone (Orbot VPN) não há proxy para instalar no app, e a
      // confirmação pergunta ao Tor Project (até 25 s com a rede ruim). O
      // main.dart esperava por ela antes de abrir o app. Agora ela roda em
      // segundo plano; a HomeScreen e a tela de privacidade esperam por ela.
      if (modoVpn) {
        unawaited(_probeDaemon());
        return;
      }
      // v1003: a rota do proxy entra JÁ, em modo direto, antes do primeiro
      // cliente HTTP. O WebSocket dos relays e os Dio dos serviços guardam a
      // rota que existia quando nasceram: com o Orbot fora no boot (v967),
      // nenhuma rota era instalada e, quando o Orbot subia, o `recheck`
      // instalava o proxy só para clientes novos. A tela dizia "IP oculto"
      // com os relays vendo o IP real até reiniciar o app.
      SocksProxy.initProxy(proxy: 'DIRECT');
      _rotaNoBoot = true;
      // v967 [CRITICO]: so instalar o proxy se o daemon RESPONDER.
      //
      // Antes: o proxy era instalado ANTES de checar o daemon, e nunca era
      // removido se o Orbot nao estivesse rodando. Resultado medido no iPhone

      // e TODO o trafego do app tentando sair por 127.0.0.1:39050 ? que nao
      // existe. Sintomas: preco do BTC preso em "carregando", relays sem
      // resposta, ordem criada nunca publicada, lista de disponiveis vazia.
      // No Android o mesmo acontecia com a porta 9050.
      //
      // Agora: checa primeiro. Se o daemon nao responde, NAO instala o proxy
      // e o app funciona normalmente (o usuario ve o aviso na tela de
      // privacidade e pode abrir o Orbot quando quiser).
      final daemonOk = await _probeDaemon();
      if (!daemonOk) {
        _removeProxy();
        _active = false;
        broLog('Tor: ligado nas configuracoes mas o daemon NAO responde em '
            '$proxySpec ? proxy NAO instalado (app segue direto)');
        return;
      }
      _installProxy();
      broLog(modoVpn
          ? 'Tor: ativo pelo Orbot VPN (sem proxy no app)'
          : 'Tor: proxy instalado em $proxySpec (daemon OK)');
    } catch (e) {
      broLog('⚠️ Tor: falha ao inicializar ($e)');
      _lastError = e.toString();
    }
  }

  /// Liga/desliga em runtime. Retorna true se o estado final é o pedido.
  Future<bool> setEnabled(bool enabled) async {
    _enabled = enabled;
    _lastError = null;
    await StorageService().saveTorEnabled(enabled);

    if (!enabled) {
      _removeProxy();
      _active = false;
      broLog('🧅 Tor: desligado — tráfego volta a sair direto');
      return true;
    }

    // v967: mesma regra do initialize ? checar ANTES de instalar.
    // Manter o proxy com o daemon fora deixava o app sem rede nenhuma
    // (preco, relays, ordens). Melhor seguir direto e avisar.
    final ok = await _probeDaemon();
    if (!ok) {
      _removeProxy();
      _active = false;
      broLog('Tor: ligado, mas o daemon não respondeu em $proxySpec ? '
          'proxy NAO instalado (app segue direto)');
      return false;
    }
    _installProxy();
    return true;
  }

  void _installProxy() {
    if (modoVpn) return;
    try {
      SocksProxy.initProxy(proxy: proxySpec);
      _active = true;
    } catch (e) {
      _active = false;
      _lastError = e.toString();
      broLog('❌ Tor: falha ao instalar proxy ($e)');
    }
  }

  void _removeProxy() {
    if (modoVpn) return;
    try {
      // "DIRECT" desliga o roteamento sem remover o HttpOverrides.
      SocksProxy.setProxy('DIRECT');
    } catch (e) {
      broLog('⚠️ Tor: falha ao remover proxy ($e)');
    }
  }

  /// Testa se o daemon SOCKS5 está escutando. Não faz requisição externa —
  /// só abre um socket TCP local, o que é instantâneo e não vaza nada.
  Future<bool> _probeDaemon() async {
    if (modoVpn) return _probeVpn();
    Socket? socket;
    try {
      socket = await Socket.connect(
        '127.0.0.1',
        _port,
        timeout: const Duration(seconds: 3),
      );
      _active = true;
      _lastError = null;
      broLog('✅ Tor: daemon SOCKS5 respondendo em 127.0.0.1:$_port');
      return true;
    } catch (e) {
      _active = false;
      _lastError = 'Orbot/Tor não está rodando em 127.0.0.1:$_port';
      broLog('⚠️ Tor: daemon não respondeu ($e)');
      return false;
    } finally {
      try {
        socket?.destroy();
      } catch (_) {}
    }
  }

  /// Recheca o daemon (usado pelo botão "Verificar" da tela de privacidade).
  /// v970: forca o estado "proxy instalado" para teste.
  ///
  /// O cenario real do bug: o Orbot estava rodando quando o app abriu (proxy
  /// instalado, `_active = true`), e CAIU antes do pagamento. Sem este hook
  /// nao da para reproduzir ? `setEnabled(true)` ja checa o daemon.
  @visibleForTesting
  void debugForceActiveForV970(bool ativo) {
    _enabled = ativo;
    _active = ativo;
    if (ativo) {
      _installProxy();
    } else {
      _removeProxy();
    }
  }

  /// v972: recheca o daemon E ajusta o proxy ao resultado.
  ///
  /// Antes so devolvia o probe: quando o Orbot voltava, a tela de privacidade
  /// mostrava "ativo" sem o proxy estar instalado (trafego saia sem Tor), e
  /// quando o Orbot caia, o proxy continuava instalado e o app travava.
  ///
  /// Agora o estado do proxy segue o daemon nos dois sentidos.
  Future<bool> recheck() async {
    if (!_enabled) return false;
    // v973 [CRITICO]: `_probeDaemon` JA muda `_active`. As condicoes
    // `if (!_active)` / `if (_active)` do v972 nunca disparavam, entao o
    // proxy nunca era instalado nem removido:
    //   - Orbot caiu  -> proxy ficava instalado e o app sem rede;
    //   - Orbot voltou -> tela dizia "ativo" com o trafego saindo direto.
    //
    // Agora o proxy segue o resultado do probe, sem olhar `_active`.
    final ok = await _probeDaemon();
    if (ok) {
      _installProxy();
    } else {
      _removeProxy();
      _active = false;
    }
    return ok;
  }

  /// v876 — Escopo temporário para operações que o Tor NÃO suporta.
  ///
  /// ## Por que existe
  ///
  /// O SDK Breez/Spark é Rust nativo e NÃO respeita o `HttpOverrides` do Dart.
  /// Ele só passa pelo Tor se o Orbot estiver em modo VPN — e aí os servidores
  /// do Spark rejeitam a saída Tor (`PermissionDenied`, CloudFront bloqueia).
  /// Resultado: com Tor ligado, pagamento falha sempre.
  ///
  /// ## O que faz
  ///
  /// Desliga o proxy APENAS durante `action` e restaura o estado anterior no
  /// `finally`. O chamador deve envolver SOMENTE a chamada de pagamento —
  /// nunca a publicação do resultado nos relays (essa volta pelo Tor).
  ///
  /// ## Privacidade — o que o usuário precisa saber
  ///
  /// Durante o pagamento, o tráfego do SDK sai pelo IP real. Isso é inevitável
  /// enquanto o SDK não suportar proxy. O que NÃO fazemos é esconder isso: a
  /// tela de privacidade avisa, e o log registra cada janela.
  ///
  /// Importante: o pagamento Lightning não revela o npub ao servidor do Spark
  /// (ele vê a invoice, não a identidade Nostr). O vínculo que o Tor protege —
  /// relay vendo IP + npub juntos — continua protegido, porque a publicação
  /// do resultado acontece DEPOIS, já com o Tor restaurado.
  Future<T> withTorBypassed<T>(
    Future<T> Function() action, {
    String reason = 'pagamento',
  }) async {
    final wasEnabled = _enabled;
    // v969: se o Tor esta ligado mas o proxy NAO esta ativo (daemon fora),
    // nao ha o que suspender. Sem isso, o `finally` reinstalava o proxy e
    // derrubava a rede de novo depois do primeiro pagamento.
    // v994: VPN do sistema (Orbot iOS) nao se suspende de dentro do app.
    if (!wasEnabled || !_active || modoVpn) {
      return action();
    }

    broLog('Tor: suspendendo temporariamente para $reason '
        '(SDK Spark nao suporta proxy)');
    try {
      _removeProxy();
      _active = false;
      return await action();
    } finally {
      // v969 [CRITICO]: so religar se o daemon RESPONDER.
      //
      // Antes: `_installProxy()` incondicional. Com Tor ligado e Orbot fora,
      // o primeiro pagamento suspendia o proxy, e o `finally` o reinstalava
      // ? derrubando a rede. O Bro publica o resultado logo depois de pagar,
      // entao voltavam o "Sincronizando" eterno, o preco preso e a ordem que
      // nao publica.
      if (await _probeDaemon()) {
        _installProxy();
        broLog('Tor: restaurado apos $reason');
      } else {
        _removeProxy();
        _active = false;
        broLog('Tor: daemon nao respondeu apos $reason ? proxy NAO '
            'reinstalado (app segue direto)');
      }
    }
  }
}
