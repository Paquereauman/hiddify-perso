import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hiddify/core/http_client/dio_http_client.dart';
import 'package:hiddify/core/http_client/http_client_provider.dart';
import 'package:hiddify/core/notification/in_app_notification_controller.dart';
import 'package:hiddify/core/preferences/preferences_provider.dart';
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

// The page carries the country Google sees the visitor in, as in `,2,1,200,"DEU"`.
final _countryPattern = RegExp(r',2,1,200,"([A-Z]{3})"');

// Countries where Google does not offer Gemini.
const _unsupportedCountries = {"CHN", "HKG", "MAC", "RUS", "BLR", "IRN", "PRK", "SYR", "CUB"};

// The same countries as two-letter codes, as in the `loc=HK` line of Cloudflare's trace page.
const _unsupportedExits = {"CN", "HK", "MO", "RU", "BY", "IR", "KP", "SY", "CU"};

/// Whether the server's real exit country, read from Cloudflare's [trace] page, is offered Gemini.
/// Some servers send gemini.google.com through another country but not the rest of Google, so the
/// web page loads while the Gemini app answers "This country isn't supported".
bool geminiAllowedFromExit(String trace) {
  final country = RegExp(r'^loc=([A-Z]{2})', multiLine: true).firstMatch(trace)?.group(1);
  return country == null || !_unsupportedExits.contains(country);
}

/// Google sends addresses it places in China or Hong Kong from google.com to google.com.hk, even
/// when other databases say Singapore or elsewhere. The Gemini app refuses those.
bool googleSeesChina(String? redirect) {
  final host = redirect == null ? "" : Uri.tryParse(redirect)?.host ?? "";
  return host.endsWith("google.com.hk") || host.endsWith("google.cn");
}

/// Whether the Gemini page [body] was served to a country where Gemini is offered.
bool geminiAvailableIn(String body) {
  final country = _countryPattern.firstMatch(body)?.group(1);
  return country != null && !_unsupportedCountries.contains(country);
}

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
  Future<HttpClientResponse> open(String url, {bool followRedirects = true}) async {
    final req = await client.getUrl(Uri.parse(url)).timeout(timeout);
    req
      ..persistentConnection = false
      ..followRedirects = followRedirects;
    return req.close().timeout(timeout);
  }

  Future<(int, String)> get(String url) async {
    final res = await open(url);
    return (res.statusCode, await res.transform(utf8.decoder).join().timeout(timeout));
  }

  Future<String?> redirectOf(String url) async {
    final res = await open(url, followRedirects: false);
    await res.drain<void>().timeout(timeout);
    return res.headers.value(HttpHeaders.locationHeader);
  }

  try {
    final (page, trace, redirect) = await (
      get("https://gemini.google.com/"),
      get("https://www.cloudflare.com/cdn-cgi/trace"),
      redirectOf("https://www.google.com/"),
    ).wait;
    final works =
        page.$1 == 200 &&
        geminiAvailableIn(page.$2) &&
        geminiAllowedFromExit(trace.$2) &&
        !googleSeesChina(redirect);
    return works ? GeminiAccess.ok : GeminiAccess.blocked;
  } catch (_) {
    return GeminiAccess.unreachable;
  } finally {
    client.close(force: true);
  }
}

/// The servers already tested, by tag, kept across restarts.
typedef GeminiServers = ({Set<String> ok, Set<String> blocked});

class GeminiServersNotifier extends Notifier<GeminiServers> {
  static const _okKey = "gemini_ok_servers";
  static const _blockedKey = "gemini_blocked_servers";

  @override
  GeminiServers build() {
    final prefs = ref.watch(sharedPreferencesProvider).requireValue;
    return (ok: {...?prefs.getStringList(_okKey)}, blocked: {...?prefs.getStringList(_blockedKey)});
  }

  /// Records a test of [tag]. No answer says nothing about Gemini: the server stays as it was.
  Future<void> record(String tag, GeminiAccess access) async {
    if (access == GeminiAccess.unreachable) return;
    final works = access == GeminiAccess.ok;
    await _save((
      ok: works ? {...state.ok, tag} : state.ok.difference({tag}),
      blocked: works ? state.blocked.difference({tag}) : {...state.blocked, tag},
    ));
  }

  /// Forgets every result, so all servers are tested again.
  Future<void> clear() => _save((ok: {}, blocked: {}));

  Future<void> _save(GeminiServers next) async {
    state = next;
    final prefs = ref.read(sharedPreferencesProvider).requireValue;
    await prefs.setStringList(_okKey, next.ok.toList());
    await prefs.setStringList(_blockedKey, next.blocked.toList());
  }
}

final geminiServersProvider = NotifierProvider<GeminiServersNotifier, GeminiServers>(GeminiServersNotifier.new);

final geminiAccessProvider = FutureProvider.autoDispose<GeminiAccess>((ref) async {
  // test again each time the VPN (re)connects or the server changes
  if (!ref.watch(serviceRunningProvider)) return GeminiAccess.unreachable;
  final server = ref.watch(proxiesOverviewNotifierProvider.select((group) => group.valueOrNull?.selected));
  var outdated = false; // the server changed during the test: the result belongs to neither
  ref.onDispose(() => outdated = true);
  final result = await testGemini(ref.watch(httpClientProvider));
  if (!outdated && server != null) await ref.read(geminiServersProvider.notifier).record(server, result);
  return result;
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
    final servers = ref.watch(geminiServersProvider);
    final switching = useState<String?>(null); // the server being tried
    final progress = useState("");
    final stopped = useRef(false);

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
      final memory = ref.read(geminiServersProvider.notifier);
      final known = ref.read(geminiServersProvider);
      final original = group.selected;
      if (access.valueOrNull == GeminiAccess.blocked) await memory.record(original, GeminiAccess.blocked);
      int delay(int d) => d <= 0 || d >= 65000 ? 1 << 30 : d; // untested / timeout: last
      int rank(String tag) => known.ok.contains(tag) ? 0 : 1;
      // every server, resting ones too (selecting one loads it), except those known not to work:
      // first those known to work, then the others, fastest first
      final candidates =
          group.items
              .where(
                (e) =>
                    !e.isGroup &&
                    !isHiddenTag(e.tag) &&
                    !{'direct', 'block', 'dns'}.contains(e.type) &&
                    !known.blocked.contains(e.tag) &&
                    e.tag != original,
              )
              .map((e) => (tag: e.tag, delay: delay(e.urlTestDelay)))
              .toList()
            ..sort(
              (a, b) => rank(a.tag) != rank(b.tag) ? rank(a.tag) - rank(b.tag) : a.delay.compareTo(b.delay),
            );
      if (candidates.isEmpty) {
        return notifications.showErrorToast("Plus aucun serveur à tester : touche « Tout retester »");
      }
      final notifier = ref.read(proxiesOverviewNotifierProvider.notifier);
      stopped.value = false;
      try {
        for (final (i, server) in candidates.indexed) {
          if (!context.mounted || !ref.read(serviceRunningProvider) || stopped.value) break;
          progress.value = "${i + 1}/${candidates.length}";
          switching.value = server.tag;
          await notifier.changeProxy(group.tag, server.tag);
          if (ref.read(proxiesOverviewNotifierProvider).valueOrNull?.selected != server.tag) continue;
          await Future<void>.delayed(const Duration(milliseconds: 500));
          var result = await testGemini(http, timeout: const Duration(seconds: 6));
          if (result == GeminiAccess.unreachable && !stopped.value) {
            // a server just woken may need a moment
            await Future<void>.delayed(const Duration(seconds: 2));
            result = await testGemini(http, timeout: const Duration(seconds: 6));
          }
          await memory.record(server.tag, result);
          if (result == GeminiAccess.ok) {
            notifications.showSuccessToast("Gemini marche avec ${server.tag}");
            return;
          }
        }
        // none found or stopped: back to the server the user had
        if (!context.mounted || !ref.read(serviceRunningProvider)) return;
        await notifier.changeProxy(group.tag, original);
        if (!stopped.value) notifications.showErrorToast("Aucun serveur compatible Gemini trouvé");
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
                      switching.value == null ? "Gemini" : "Test ${progress.value} · ${switching.value}",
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
          if (switching.value != null)
            TextButton(onPressed: () => stopped.value = true, child: const Text("Arrêter"))
          else if (servers.ok.isNotEmpty || servers.blocked.isNotEmpty)
            TextButton(
              onPressed: () => ref.read(geminiServersProvider.notifier).clear(),
              child: Text("${servers.ok.length} compatibles · ${servers.blocked.length} écartés · Tout retester"),
            ),
        ],
      ),
    );
  }
}
