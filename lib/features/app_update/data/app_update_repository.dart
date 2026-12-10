import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/http_client/dio_http_client.dart';
import 'package:hiddify/core/model/constants.dart';
import 'package:hiddify/core/model/environment.dart';
import 'package:hiddify/core/utils/exception_handler.dart';
import 'package:hiddify/features/app_update/data/github_release_parser.dart';
import 'package:hiddify/features/app_update/model/app_update_failure.dart';
import 'package:hiddify/features/app_update/model/remote_version_entity.dart';
import 'package:hiddify/utils/utils.dart';
import 'package:version/version.dart';

abstract interface class AppUpdateRepository {
  TaskEither<AppUpdateFailure, RemoteVersionEntity> getLatestVersion({
    bool includePreReleases = false,
    Release release = Release.general,
  });
}

class AppUpdateRepositoryImpl with ExceptionHandler, InfraLogger implements AppUpdateRepository {
  AppUpdateRepositoryImpl({required this.httpClient});

  final DioHttpClient httpClient;

  @override
  TaskEither<AppUpdateFailure, RemoteVersionEntity> getLatestVersion({
    bool includePreReleases = false,
    Release release = Release.general,
  }) {
    return exceptionHandler(() async {
      if (!release.allowCustomUpdateChecker) {
        throw Exception("custom update checkers are not supported");
      }
      final response = await httpClient.get<List>(Constants.githubReleasesApiUrl);
      if (response.statusCode != 200 || response.data == null) {
        loggy.warning("failed to fetch latest version info");
        return left(const AppUpdateFailure.unexpected());
      }

      final releases = [
        for (final json in response.data!)
          if (GithubReleaseParser.parse((json as Map).cast<String, dynamic>()) case final parsed?)
            if (includePreReleases || !parsed.preRelease) parsed,
      ];
      if (releases.isEmpty) return left(const AppUpdateFailure.unexpected());
      // the newest by version, not by the order GitHub lists them in
      final latest = releases.reduce((a, b) => compareVersions(b.version, b.buildNumber, a.version, a.buildNumber) > 0 ? b : a);
      return right(latest);
    }, AppUpdateFailure.unexpected);
  }

  /// perso : PandaVPN keeps Hiddify's X.Y.Z and ships its own updates as new build numbers
  /// (tag v5.9.15+50916), so the build number breaks ties.
  static int compareVersions(String v1, String build1, String v2, String build2) {
    final byVersion = Version.parse(v1).compareTo(Version.parse(v2));
    if (byVersion != 0) return byVersion;
    return (int.tryParse(build1) ?? 0).compareTo(int.tryParse(build2) ?? 0);
  }
}
