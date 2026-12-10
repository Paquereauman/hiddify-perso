import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:hiddify/core/http_client/http_client_provider.dart';
import 'package:hiddify/features/connection/notifier/connection_notifier.dart';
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

final geminiAccessProvider = FutureProvider.autoDispose<GeminiAccess>((ref) async {
  final cancelToken = CancelToken();
  ref.onDispose(cancelToken.cancel);
  final client = ref.watch(httpClientProvider);
  // test again each time the VPN (re)connects
  if (!ref.watch(serviceRunningProvider)) return GeminiAccess.unreachable;
  try {
    final res = await client.get<String>(
      "https://gemini.google.com/",
      cancelToken: cancelToken,
      userAgent: _browserUa,
      proxyOnly: true,
      responseType: ResponseType.plain,
    );
    final body = res.data ?? "";
    return body.contains(_availableMarker) ? GeminiAccess.ok : GeminiAccess.blocked;
  } catch (_) {
    return GeminiAccess.unreachable;
  }
});

/// Small "Gemini ✓ / ✗" badge shown on the home page while the VPN is on. Tap to test again.
class GeminiCheckBadge extends ConsumerWidget {
  const GeminiCheckBadge({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(serviceRunningProvider)) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final access = ref.watch(geminiAccessProvider);

    final (Widget icon, String tip) = switch (access) {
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

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Tooltip(
        message: tip,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: access.isLoading ? null : () => ref.invalidate(geminiAccessProvider),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                icon,
                const SizedBox(width: 6),
                Text("Gemini", style: theme.textTheme.labelLarge),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
