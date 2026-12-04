import 'package:flutter/material.dart';

import '../api/client.dart';
import '../state/app_state.dart';
import '../widgets/common.dart';
import '../widgets/tv_settings_list.dart';

/// Discord 播放動態: 用 Discord 官方授權 (Discord Social SDK) 連結帳號.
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
                      '使用 Discord 官方授權：有安裝 Discord App 會直接開啟，否則使用瀏覽器',
                      () => _run(_link))
                else ...[
                  _tile('重新授權', '改用其他 Discord 帳號或重新取得授權', () => _run(_link)),
                  _tile('中斷連結', '撤銷授權並刪除這台裝置保存的 Discord 資料',
                      () => _run(_unlink)),
                ],
                const Padding(
                    padding: EdgeInsets.all(16),
                    child: Text('每個 aniGamerPlus 伺服器帳號分別連結 Discord；'
                        '授權資料只保存在這台裝置的系統安全儲存區，不會上傳到伺服器。'
                        '登出或切換帳號時會清除目前顯示的動態。')),
              ],
            ]));
          },
        ),
      );
}
