import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hiddify/core/http_client/dio_http_client.dart';
import 'package:hiddify/core/http_client/http_client_provider.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
import 'package:hiddify/features/proxy/data/single_proxy_config.dart';
import 'package:hiddify/features/proxy/overview/proxies_overview_notifier.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// Gemini reachability through the VPN.
/// ok: Gemini works from the server's country; blocked: page loads but Gemini
/// is not offered there; unreachable: no answer (network / server down).
enum GeminiAccess { ok, blocked, unreachable }

// Desktop browser UA: Google serves the full page (with the availability flag) only to browsers.
const _browserUa =
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

// Same marker the RegionRestrictionCheck scripts use: present when Gemini is available in the region.
const _availableMarker = "45631641,null,true";

/// Loads gemini.google.com through the VPN with a fresh connection, so that right after a server
/// change the test goes out through the new server and not through a kept-alive old one.
Future<GeminiAccess> testGemini(DioHttpClient http, {Duration timeout = const Duration(seconds: 10)}) async {
  // in VPN mode the local port is closed and the VPN carries the request (as in DioHttpClient.get)
  final portOpen = await http.isPortOpen("127.0.0.1", http.port, timeout: const Duration(seconds: 1));
  final client = HttpClient()
    ..userAgent = _browserUa
    ..connectionTimeout = timeout
    ..findProxy = (_) {
      if (!portOpen) return "DIRECT";
      final proxy = http.secret.isEmpty ? "localhost:${http.port}" : "hiddify:${http.secret}@localhost:${http.port}";
      return "PROXY $proxy";
    };
  try {
    final req = await client.getUrl(Uri.parse("https://gemini.google.com/")).timeout(timeout);
    req.persistentConnection = false;
    final res = await req.close().timeout(timeout);
    final body = await res.transform(utf8.decoder).join().timeout(timeout);
    return body.contains(_availableMarker) ? GeminiAccess.ok : GeminiAccess.blocked;
  } catch (_) {
    return GeminiAccess.unreachable;
  } finally {
    client.close(force: true);
  }
}

final geminiAccessProvider = FutureProvider.autoDispose<GeminiAccess>((ref) async {
  // test again each time the VPN (re)connects
  if (!ref.watch(serviceRunningProvider)) return GeminiAccess.unreachable;
  return testGemini(ref.watch(httpClientProvider));
});

/// "Gemini ✓ / ✗" badge on the home page while the VPN is on (tap to test again), and a button that
/// switches to the first server Gemini works with.
class GeminiCheckBadge extends HookConsumerWidget {
  const GeminiCheckBadge({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(serviceRunningProvider)) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final access = ref.watch(geminiAccessProvider);
    // keeps the server list alive for the switch
    final group = ref.watch(proxiesOverviewNotifierProvider).valueOrNull;
    final switching = useState<String?>(null); // the server being tried

    final (Widget icon, String tip) = switch (access) {
      _ when switching.value != null => (
        const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
        "Test de ${switching.value}…",
      ),
      AsyncData(value: GeminiAccess.ok) => (
        const Icon(Icons.check_circle, color: Colors.green, size: 20),
        "Gemini marche avec ce serveur",
      ),
      AsyncData(value: GeminiAccess.blocked) => (
        const Icon(Icons.cancel, color: Colors.red, size: 20),
        "Gemini n'est pas disponible dans le pays de ce serveur",
      ),
      AsyncData() || AsyncError() => (
        const Icon(Icons.cloud_off, color: Colors.orange, size: 20),
        "Gemini injoignable (réseau)",
      ),
      _ => (
        const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
        "Test de Gemini…",
      ),
    };

    Future<void> switchToGemini() async {
      final notifications = ref.read(inAppNotificationControllerProvider);
      if (group == null) return notifications.showErrorToast("Liste des serveurs indisponible");
      final http = ref.read(httpClientProvider);
      final original = group.selected;
      int delay(int d) => d <= 0 || d >= 65000 ? 1 << 30 : d; // untested / timeout: last
      final candidates =
          group.items
              .where(
                (e) =>
                    !e.isGroup &&
                    !e.resting &&
                    !isHiddenTag(e.tag) &&
                    !{'direct', 'block', 'dns'}.contains(e.type) &&
                    e.tag != original,
              )
              .toList()
            ..sort((a, b) => delay(a.urlTestDelay).compareTo(delay(b.urlTestDelay)));
      final notifier = ref.read(proxiesOverviewNotifierProvider.notifier);
      try {
        for (final server in candidates.take(20)) {
          if (!context.mounted || !ref.read(serviceRunningProvider)) return;
          switching.value = server.tag;
          await notifier.changeProxy(group.tag, server.tag);
          await Future<void>.delayed(const Duration(milliseconds: 500));
          if (await testGemini(http) == GeminiAccess.ok) {
            notifications.showSuccessToast("Gemini marche avec ${server.tag}");
            return;
          }
        }
        // none works: back to the server the user had
        await notifier.changeProxy(group.tag, original);
        notifications.showErrorToast("Aucun serveur compatible Gemini trouvé");
      } finally {
        if (context.mounted) {
          switching.value = null;
          ref.invalidate(geminiAccessProvider);
        }
      }
    }

    final busy = access.isLoading || switching.value != null;
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Tooltip(
            message: tip,
            child: InkWell(
              borderRadius: BorderRadius.circular(16),
              onTap: busy ? null : () => ref.invalidate(geminiAccessProvider),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    icon,
                    const SizedBox(width: 6),
                    Text(
                      switching.value == null ? "Gemini" : "Gemini · ${switching.value}",
                      style: theme.textTheme.labelLarge,
                    ),
                  ],
                ),
              ),
            ),
          ),
          // shown unless the current server already works with Gemini
          if (access case AsyncData(value: != GeminiAccess.ok) || AsyncError() when switching.value == null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: FilledButton.tonalIcon(
                onPressed: switchToGemini,
                icon: const Icon(Icons.swap_horiz_rounded),
                label: const Text("Switch to Gemini compatible VPN"),
              ),
            ),
        ],
      ),
    );
  }
}
