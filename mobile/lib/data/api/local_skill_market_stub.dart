import '../models/skill_models.dart';
import 'local_skill_market.dart';

bool get supportsLocalSkillMarket => false;

Future<SkillSearchResponse> discoverSkillsLocally({
  required String query,
  String source = 'all',
  int limit = 20,
  bool enableSkillsSh = true,
  bool enableClawHub = true,
  String skillsShSearchUrl = kDefaultSkillsShSearchUrl,
  String clawHubSearchUrl = kDefaultClawHubSearchUrl,
}) {
  throw UnsupportedError('Web 端不支持本机直连公开技能市场');
}

Future<String> resolveLocalClawHubFederatedSpec({
  required String owner,
  required String slug,
  String clawHubSearchUrl = kDefaultClawHubSearchUrl,
}) async {
  return '';
}
