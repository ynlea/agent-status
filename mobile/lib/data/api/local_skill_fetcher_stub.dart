import 'local_skill_fetcher.dart';
import 'local_skill_market.dart';

bool get supportsLocalSkillFetch => false;

Future<LocalSkillFetchOutcome> fetchSkillLocallyForUpload({
  required String sourceInput,
  String ref = '',
  String subpath = '',
  required int maxCompressedBytes,
  required int maxUncompressedBytes,
  required int maxFileCount,
  String clawHubSearchUrl = kDefaultClawHubSearchUrl,
  String? clawHubDownloadBaseUrl,
  bool allowLoopbackForTest = false,
}) {
  throw const LocalSkillFetchException(
    '当前平台不支持本机直接拉取技能',
    fallbackToServer: true,
  );
}
