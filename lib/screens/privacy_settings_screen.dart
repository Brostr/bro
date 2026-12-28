import 'dart:async';

import 'package:flutter/material.dart';
import 'dart:io' show Platform;
import '../l10n/app_localizations.dart';
import '../services/storage_service.dart';
import '../services/biometric_lock_service.dart';
import '../services/tor_service.dart';

/// v1003: chave do texto do Tor na tela, pelo estado REAL.
///
/// Caso 09/12 (iPhone, v992, Orbot conectado em modo VPN): o placar dizia
/// "Tor ativo - IP oculto" e somava 25 pontos só porque o botão estava
/// ligado, enquanto a linha do Tor dizia "Orbot não detectado".
@visibleForTesting
String chaveDoEstadoTor({
  required bool ligado,
  required bool protegendo,
  required bool precisaReiniciar,
  required bool modoVpn,
}) {
  if (!ligado) return 'privacy_hides_real_ip';
  if (precisaReiniciar) return 'privacy_tor_restart_needed';
  if (protegendo) return 'privacy_ip_hidden';
  return modoVpn ? 'privacy_tor_vpn_off' : 'privacy_tor_socks_off';
}

/// v1003: o Tor só soma pontos quando está de fato protegendo o tráfego.
@visibleForTesting
int pontuacaoDePrivacidade({
  required bool torProtegendo,
  required bool nip44,
  required bool ocultarSaldo,
}) =>
    50 + (torProtegendo ? 25 : 0) + (nip44 ? 15 : 0) + (ocultarSaldo ? 10 : 0);

class PrivacySettingsScreen extends StatefulWidget {
  const PrivacySettingsScreen({Key? key}) : super(key: key);

  @override
  State<PrivacySettingsScreen> createState() => _PrivacySettingsScreenState();
}

class _PrivacySettingsScreenState extends State<PrivacySettingsScreen> {
  bool _torEnabled = false;
  bool _torActive = false;
  bool _nip44Enabled = true;
  bool _hideBalance = false;
  bool _sharePaymentReceipts = false;
  bool _biometricLock = false;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    // v659: carregar do storage de verdade (antes era TODO — o toggle de Tor
    // resetava a cada abertura do app, como o usuário reportou).
    final storage = StorageService();
    _torEnabled = await storage.getTorEnabled();
    _torActive = TorService.instance.isActive;
    _nip44Enabled = await storage.getNip44Enabled();
    _hideBalance = await storage.getHideBalance();
    _sharePaymentReceipts = await storage.getShareReceipts();
    _biometricLock = await storage.getBiometricLock();
    setState(() => _isLoading = false);
    // v1003: no iPhone a verificação do Orbot VPN roda em segundo plano
    // desde o boot; quando ela terminar, a tela mostra o resultado.
    final tor = TorService.instance;
    unawaited(tor.aguardarVerificacao().then((_) {
      if (mounted) setState(() => _torActive = tor.isActive);
    }));
  }

  /// v1003: o tráfego do app está saindo pelo Tor (não só o botão ligado).
  bool get _torProtegendo =>
      _torEnabled && _torActive && !TorService.instance.precisaReiniciar;

  Future<void> _saveSetting(String key, bool value) async {
    // v659: salvar de verdade no storage (antes era TODO — nada persistia).
    final storage = StorageService();
    switch (key) {
      case 'tor_enabled':
        await storage.saveTorEnabled(value);
        break;
      case 'nip44_enabled':
        await storage.saveNip44Enabled(value);
        break;
      case 'hide_balance':
        await storage.saveHideBalance(value);
        break;
      case 'share_receipts':
        await storage.saveShareReceipts(value);
        break;
      case 'biometric_lock':
        await BiometricLockService().setEnabled(value);
        break;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(AppLocalizations.of(context).t('privacy_setting_saved')),
        backgroundColor: Colors.green,
        duration: const Duration(seconds: 1),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0A0A0A),
      appBar: AppBar(
        backgroundColor: const Color(0xF70A0A0A),
        elevation: 0,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
        title: Text(
          AppLocalizations.of(context).t('privacy_title'),
          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
        ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Container(color: const Color(0x33FF6B35), height: 1),
        ),
      ),
      body: _isLoading
          ? const Center(child: CircularProgressIndicator(color: Color(0xFFFF6B6B)))
          : SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Privacy score
                  _buildPrivacyScore(),
                  const SizedBox(height: 24),
                  
                  // Network section
                  _buildSectionTitle(AppLocalizations.of(context).t('privacy_network'), Icons.wifi),
                  const SizedBox(height: 12),
                  _buildTorSetting(),
                  const SizedBox(height: 24),
                  
                  // Encryption section
                  _buildSectionTitle(AppLocalizations.of(context).t('privacy_encryption'), Icons.lock),
                  const SizedBox(height: 12),
                  _buildNip44Setting(),
                  const SizedBox(height: 24),
                  
                  // Display section
                  _buildSectionTitle(AppLocalizations.of(context).t('privacy_display'), Icons.visibility),
                  const SizedBox(height: 12),
                  _buildHideBalanceSetting(),
                  const SizedBox(height: 12),
                  _buildBiometricLockSetting(),
                  const SizedBox(height: 24),
                  
                  // Relays
                  _buildRelaysButton(),
                  
                  // Espaço para safe area (botões de navegação)
                  SizedBox(height: MediaQuery.of(context).padding.bottom + 24),
                ],
              ),
            ),
    );
  }

  Widget _buildPrivacyScore() {
    final score = pontuacaoDePrivacidade(
      torProtegendo: _torProtegendo,
      nip44: _nip44Enabled,
      ocultarSaldo: _hideBalance,
    );
    
    Color scoreColor;
    String scoreLabel;
    final t = AppLocalizations.of(context).t;
    if (score >= 80) {
      scoreColor = Colors.green;
      scoreLabel = t('privacy_excellent');
    } else if (score >= 60) {
      scoreColor = const Color(0xFFFF6B6B);
      scoreLabel = t('privacy_good');
    } else {
      scoreColor = Colors.orange;
      scoreLabel = t('privacy_can_improve');
    }
    
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            scoreColor.withOpacity(0.2),
            scoreColor.withOpacity(0.05),
          ],
        ),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: scoreColor.withOpacity(0.3)),
      ),
      child: Row(
        children: [
          Container(
            width: 80,
            height: 80,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                colors: [scoreColor.withOpacity(0.3), scoreColor.withOpacity(0.1)],
              ),
              border: Border.all(color: scoreColor, width: 3),
            ),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '$score',
                    style: TextStyle(
                      color: scoreColor,
                      fontSize: 28,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  Text(
                    '/100',
                    style: TextStyle(
                      color: scoreColor.withOpacity(0.7),
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 20),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  t('privacy_score'),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  scoreLabel,
                  style: TextStyle(
                    color: scoreColor,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  !_torEnabled
                      ? t('privacy_enable_tor_hint')
                      : _torProtegendo
                          ? t('privacy_tor_active')
                          : TorService.instance.precisaReiniciar
                              ? t('privacy_tor_restart_needed')
                              : t('privacy_tor_not_protecting'),
                  style: const TextStyle(
                    color: Color(0x99FFFFFF),
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionTitle(String title, IconData icon) {
    return Row(
      children: [
        Icon(icon, color: const Color(0xFFFF6B6B), size: 20),
        const SizedBox(width: 8),
        Text(
          title,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 18,
            fontWeight: FontWeight.w600,
          ),
        ),
      ],
    );
  }

  Widget _buildTorSetting() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0x0DFFFFFF),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: _torEnabled ? const Color(0x339C27B0) : const Color(0x33FFFFFF),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: _torEnabled 
                      ? const Color(0x339C27B0)
                      : const Color(0x1AFFFFFF),
                  shape: BoxShape.circle,
                ),
                child: Text(
                  '🧅',
                  style: TextStyle(fontSize: _torEnabled ? 24 : 20),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      AppLocalizations.of(context).t('privacy_tor_connection'),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      // v857: estado REAL, não o desejo do usuário. Antes dizia
                      // "IP oculto" só porque o toggle estava ligado, mesmo sem
                      // nenhum proxy instalado (o toggle não fazia nada).
                      AppLocalizations.of(context).t(chaveDoEstadoTor(
                        ligado: _torEnabled,
                        protegendo: _torProtegendo,
                        precisaReiniciar: TorService.instance.precisaReiniciar,
                        modoVpn: TorService.instance.modoVpn,
                      )),
                      style: TextStyle(
                        color: !_torEnabled
                            ? const Color(0x99FFFFFF)
                            : (_torProtegendo ? Colors.green : Colors.orange),
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
              Switch(
                value: _torEnabled,
                onChanged: (value) async {
                  setState(() => _torEnabled = value);
                  final ok = await TorService.instance.setEnabled(value);
                  if (!mounted) return;
                  setState(() => _torActive = ok);
                  if (value) {
                    _showTorInfo(daemonOk: ok);
                  }
                },
                activeColor: const Color(0xFF9C27B0),
              ),
            ],
          ),
          if (_torEnabled) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0x1A9C27B0),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  const Icon(Icons.info_outline, color: Color(0xFF9C27B0), size: 16),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      AppLocalizations.of(context).t('privacy_tor_slower'),
                      style: const TextStyle(color: Color(0xFFBA68C8), fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            // v857: verificação do daemon. Sem isso o usuário não tem como
            // saber se o Tor está de fato roteando o tráfego.
            InkWell(
              onTap: () async {
                final ok = await TorService.instance.recheck();
                if (!mounted) return;
                setState(() => _torActive = ok);
                final t = AppLocalizations.of(context).t;
                final reiniciar = ok && TorService.instance.precisaReiniciar;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(reiniciar
                        ? '⚠️ ${t('privacy_tor_restart_needed')}'
                        : ok
                        ? (TorService.instance.modoVpn
                            ? '✅ Tor ativo — tráfego pelo Orbot (VPN)'
                            : '✅ Tor ativo — tráfego roteado por 127.0.0.1:9050')
                        : (TorService.instance.modoVpn
                            ? '⚠️ O tráfego não está passando pelo Tor. Abra o Orbot e conecte.'
                            : '⚠️ Orbot não respondeu. Abra o Orbot e ative o modo VPN/SOCKS.')),
                    backgroundColor: ok && !reiniciar ? Colors.green : Colors.orange,
                  ),
                );
              },
              child: Row(
                children: [
                  Icon(
                    _torProtegendo ? Icons.check_circle : Icons.error_outline,
                    color: _torProtegendo ? Colors.green : Colors.orange,
                    size: 16,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    _torProtegendo ? 'Tor conectado — verificar de novo' : 'Verificar conexão Tor',
                    style: TextStyle(
                      color: _torProtegendo ? Colors.green : Colors.orange,
                      fontSize: 12,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  void _showTorInfo({bool daemonOk = true}) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        backgroundColor: const Color(0xFF1A1A1A),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            const Text('🧅', style: TextStyle(fontSize: 28)),
            const SizedBox(width: 12),
            Text(AppLocalizations.of(context).t('privacy_tor_enabled'), style: const TextStyle(color: Colors.white)),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              AppLocalizations.of(context).t('privacy_tor_info'),
              style: const TextStyle(color: Color(0xB3FFFFFF)),
            ),
            const SizedBox(height: 12),
            // v857: instrução real de uso — sem isso o toggle não funciona e
            // o usuário não tem como saber por quê.
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: (daemonOk ? Colors.green : Colors.orange).withOpacity(0.12),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                TorService.instance.modoVpn
                    ? (daemonOk
                        ? '✅ Tor ativo pelo Orbot (VPN): o tráfego do Bro passa pelo Tor.\n\n'
                            'Obs.: a carteira Lightning (Breez/Spark) recusa conexões pelo Tor. '
                            'Para pagar, pause o Orbot e ligue de novo depois.'
                        : '⚠️ Instale o Orbot (App Store) e conecte. No iPhone o Orbot funciona '
                            'como VPN: não há porta para configurar.')
                    : daemonOk
                    ? '✅ Orbot detectado. Seu tráfego de relays, API e BRIX passa pelo Tor.\n\n'
                        '${TorService.instance.precisaReiniciar ? '⚠️ Feche e abra o Bro: as conexões que já estavam abertas só passam pelo Tor depois disso.\n\n' : ''}'
                        'Obs.: se usar o Orbot em modo VPN, deixe o Bro fora da VPN, senão '
                        'a carteira Lightning não consegue pagar.'
                    : '⚠️ Instale e abra o Orbot (Play Store / App Store) e ative o modo SOCKS5. '
                        'Sem ele o Tor não tem por onde rotear.\n\n'
                        'Obs.: o SDK da carteira Lightning (Breez/Spark) usa conexão própria '
                        'e não passa pelo Tor.',
                style: TextStyle(
                  color: daemonOk ? Colors.green : Colors.orange,
                  fontSize: 12,
                ),
              ),
            ),
          ],
        ),
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.pop(context),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF9C27B0),
            ),
            child: Text(AppLocalizations.of(context).t('ok'), style: const TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  Widget _buildNip44Setting() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0x0DFFFFFF),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0x33FFFFFF)),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0x1AFF6B35),
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.enhanced_encryption, color: Color(0xFFFF6B6B)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        AppLocalizations.of(context).t('privacy_nip44_title'),
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                      decoration: BoxDecoration(
                        color: Colors.green.withOpacity(0.2),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(
                        AppLocalizations.of(context).t('privacy_recommended'),
                        style: const TextStyle(color: Colors.green, fontSize: 9),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  AppLocalizations.of(context).t('privacy_nip44_description'),
                  style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 13),
                ),
              ],
            ),
          ),
          Switch(
            value: _nip44Enabled,
            onChanged: (value) {
              setState(() => _nip44Enabled = value);
              _saveSetting('nip44_enabled', value);
            },
            activeColor: const Color(0xFFFF6B6B),
          ),
        ],
      ),
    );
  }

  Widget _buildHideBalanceSetting() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0x0DFFFFFF),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0x33FFFFFF)),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0x1AFFFFFF),
              shape: BoxShape.circle,
            ),
            child: Icon(
              _hideBalance ? Icons.visibility_off : Icons.visibility,
              color: const Color(0x99FFFFFF),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  AppLocalizations.of(context).t('privacy_hide_balance'),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  AppLocalizations.of(context).t('privacy_hide_balance_desc'),
                  style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 13),
                ),
              ],
            ),
          ),
          Switch(
            value: _hideBalance,
            onChanged: (value) {
              setState(() => _hideBalance = value);
              _saveSetting('hide_balance', value);
            },
            activeColor: const Color(0xFFFF6B6B),
          ),
        ],
      ),
    );
  }

  Widget _buildBiometricLockSetting() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0x0DFFFFFF),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0x33FFFFFF)),
      ),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: const BoxDecoration(
              color: Color(0x1AFFFFFF),
              shape: BoxShape.circle,
            ),
            child: Icon(
              _biometricLock ? Icons.fingerprint : Icons.fingerprint_outlined,
              color: const Color(0x99FFFFFF),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  AppLocalizations.of(context).t('privacy_biometric_lock'),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  AppLocalizations.of(context).t('privacy_biometric_lock_desc'),
                  style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 13),
                ),
              ],
            ),
          ),
          Switch(
            value: _biometricLock,
            onChanged: (value) async {
              // Opt-in consciente: ao ativar, verificar se o aparelho tem
              // biometria/PIN e já testar o desbloqueio uma vez — evita o
              // usuário se trancar fora sem nunca ter visto o prompt.
              if (value) {
                final bio = BiometricLockService();
                if (!await bio.isAvailable()) {
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(AppLocalizations.of(context).t('privacy_biometric_unavailable')),
                      backgroundColor: Colors.orange,
                    ),
                  );
                  return;
                }
                final ok = await bio.unlock();
                if (!ok) {
                  // v703: falha VISÍVEL — antes era `return` silencioso e o
                  // toggle simplesmente não ligava, sem explicação (caso real:
                  // logcat mostrava enabled=false e ninguém sabia por quê).
                  if (!mounted) return;
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(AppLocalizations.of(context).t('biometric_unlock_failed')),
                      backgroundColor: Colors.orange,
                    ),
                  );
                  return;
                }
              }
              setState(() => _biometricLock = value);
              _saveSetting('biometric_lock', value);
            },
            activeColor: const Color(0xFFFF6B6B),
          ),
        ],
      ),
    );
  }

  Widget _buildShareReceiptsSetting() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0x0DFFFFFF),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0x33FFFFFF)),
      ),
      child: Column(
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0x1A9C27B0),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.receipt_long, color: Color(0xFF9C27B0)),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      AppLocalizations.of(context).t('privacy_publish_receipts'),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      AppLocalizations.of(context).t('privacy_publish_receipts_desc'),
                      style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 13),
                    ),
                  ],
                ),
              ),
              Switch(
                value: _sharePaymentReceipts,
                onChanged: (value) {
                  setState(() => _sharePaymentReceipts = value);
                  _saveSetting('share_receipts', value);
                },
                activeColor: const Color(0xFF9C27B0),
              ),
            ],
          ),
          if (_sharePaymentReceipts) ...[
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0x1A9C27B0),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  const Icon(Icons.public, color: Color(0xFF9C27B0), size: 16),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      AppLocalizations.of(context).t('privacy_payments_visible'),
                      style: const TextStyle(color: Color(0xFFBA68C8), fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRelaysButton() {
    return GestureDetector(
      onTap: () => Navigator.pushNamed(context, '/relay-management'),
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: [
              const Color(0xFFFF6B6B).withOpacity(0.1),
              const Color(0xFFFF6B6B).withOpacity(0.05),
            ],
          ),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0x33FF6B35)),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0x33FF6B35),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.cloud_queue, color: Color(0xFFFF6B6B)),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    AppLocalizations.of(context).t('privacy_manage_relays'),
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    AppLocalizations.of(context).t('privacy_choose_relays'),
                    style: const TextStyle(color: Color(0x99FFFFFF), fontSize: 13),
                  ),
                ],
              ),
            ),
            const Icon(Icons.arrow_forward_ios, color: Color(0xFFFF6B6B), size: 18),
          ],
        ),
      ),
    );
  }
}
