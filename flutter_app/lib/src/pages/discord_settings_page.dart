import 'package:flutter/material.dart';

import '../api/client.dart';
import '../api/models.dart';
import '../state/app_state.dart';
import '../theme.dart';
import '../widgets/common.dart';
import '../widgets/qr_code.dart';
import '../widgets/tv_settings_list.dart';

/// Discord 播放動態: 用 Discord 官方授權 (Discord Social SDK) 連結帳號.
/// Android TV 改用 Discord 給主機用的 device flow: 電視顯示代碼與 QR 碼,
/// 使用者在手機上授權.
class DiscordSettingsPage extends StatefulWidget {
  const DiscordSettingsPage({super.key, required this.state});
  final AppState state;
  @override
  State<DiscordSettingsPage> createState() => _DiscordSettingsPageState();
}

class _DiscordSettingsPageState extends State<DiscordSettingsPage> {
  AppState get state => widget.state;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    state.discord.prepare();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      if (mounted) {
        toast(context,
            error is ApiException ? error.message : '操作失敗，請確認連線後再試。');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _link() async {
    await state.discord.authorize();
    if (!mounted || !state.discord.linked) return;
    await state.discord.setEnabled(true);
    if (mounted) toast(context, 'Discord 已連結');
  }

  Future<void> _unlink() async {
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
              title: const Text('中斷 Discord 連結？'),
              content: const Text(
                  '會撤銷 aniGamerPlus 在 Discord 上的授權並刪除這台裝置保存的資料。'
                  '其他已連結同一個 Discord 帳號的裝置也需要重新連結。'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('取消')),
                FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('中斷連結')),
              ],
            ));
    if (confirmed != true || !mounted) return;
    await state.discord.unlink();
    if (mounted) toast(context, '已中斷 Discord 連結');
  }

  Widget _tile(String title, String subtitle, VoidCallback action,
          {bool autofocus = false}) =>
      TvSettingsTile(
          label: title,
          autofocus: autofocus,
          onActivate: () {
            if (!_busy) action();
          },
          child: ListTile(
              title: Text(title),
              subtitle: Text(subtitle),
              enabled: !_busy,
              onTap: action,
              trailing: const Icon(Icons.chevron_right_rounded)));

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Discord 播放動態')),
        body: ListenableBuilder(
          listenable: state.discord,
          builder: (context, _) {
            final discord = state.discord;
            return TvSettingsList(
                child: ListView(children: [
              if (_busy || discord.authorizing) const LinearProgressIndicator(),
              ListTile(
                  title: Text(discord.name.isEmpty ? 'Discord' : discord.name),
                  subtitle: Text(discord.status)),
              if (discord.supported) ...[
                TvSettingsTile(
                    label: '顯示播放動態',
                    autofocus: true,
                    onActivate: () =>
                        _run(() => discord.setEnabled(!discord.enabled)),
                    child: SwitchListTile(
                        title: const Text('顯示播放動態'),
                        subtitle: const Text('在 Discord 顯示「正在觀看」：作品、集數、進度與暫停狀態'),
                        value: discord.enabled,
                        onChanged: _busy
                            ? null
                            : (value) => _run(() => discord.setEnabled(value)))),
                // 例如跳到 Discord App 之後沒有回來: 讓使用者自己放棄這次授權
                if (discord.deviceCode case final code?)
                  _DeviceCodePanel(code: code),
                if (discord.authorizing)
                  TvSettingsTile(
                      label: '取消授權',
                      onActivate: discord.cancelAuthorize,
                      child: ListTile(
                          title: const Text('取消授權'),
                          subtitle: const Text('放棄這次 Discord 授權'),
                          onTap: discord.cancelAuthorize,
                          trailing: const Icon(Icons.close_rounded)))
                else if (!discord.linked)
                  _tile(
                      '連結 Discord',
                      discord.television
                          ? '在電視上顯示代碼，用手機掃描 QR 碼完成 Discord 官方授權'
                          : '使用 Discord 官方授權：有安裝 Discord App 會直接開啟，否則使用瀏覽器',
                      () => _run(_link))
                else ...[
                  _tile('重新授權', '改用其他 Discord 帳號或重新取得授權', () => _run(_link)),
                  _tile('中斷連結', '撤銷授權並刪除這台裝置保存的 Discord 資料',
                      () => _run(_unlink)),
                ],
                Padding(
                    padding: const EdgeInsets.all(16),
                    child: Text(discord.television
                        ? '每個 aniGamerPlus 伺服器帳號分別連結 Discord。'
                            '電視上的授權由伺服器向 Discord 代為取得，只轉交給這台電視一次、'
                            '伺服器不保存；之後的授權資料只保存在這台裝置的系統安全儲存區。'
                            '登出或切換帳號時會清除目前顯示的動態。'
                        : '每個 aniGamerPlus 伺服器帳號分別連結 Discord；'
                            '授權資料只保存在這台裝置的系統安全儲存區，不會上傳到伺服器。'
                            '登出或切換帳號時會清除目前顯示的動態。')),
              ],
            ]));
          },
        ),
      );
}

/// 電視上的 Discord 連結代碼: QR 碼 (帶著代碼的網址) 與手動輸入用的代碼.
class _DeviceCodePanel extends StatelessWidget {
  const _DeviceCodePanel({required this.code});
  final DiscordDeviceCode code;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final site = code.verificationUri.replaceFirst('https://', '');
    final minutes = (code.expiresIn / 60).ceil();
    return Padding(
      key: const ValueKey('discord-device-code'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Wrap(
        spacing: 24,
        runSpacing: 16,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          QrCodeView(
            data: code.verificationUriComplete,
            semanticLabel: 'Discord 授權用的 QR 碼',
            size: 196,
          ),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('用手機掃描 QR 碼',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                const SizedBox(height: 6),
                Text('或在任何裝置上開啟 $site，登入 Discord 後輸入代碼：',
                    style: TextStyle(
                        fontSize: 14, height: 1.5, color: colors.onSurfaceVariant)),
                const SizedBox(height: 10),
                SelectableText(code.userCode,
                    style: const TextStyle(
                        fontSize: 34,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 4,
                        color: AgpColors.accent,
                        fontFeatures: [FontFeature.tabularFigures()])),
                const SizedBox(height: 10),
                Text('在 Discord 按下授權後，這裡會自動完成連結。代碼 $minutes 分鐘內有效。',
                    style: TextStyle(
                        fontSize: 13, height: 1.5, color: colors.onSurfaceVariant)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
