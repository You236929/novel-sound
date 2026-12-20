import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/legado_http_client.dart';

/// 站点整站 301 到新域名首页时，要把原路径搬到新域名上重试。
void main() {
  final migrate = LegadoHttpClient.debugMigrateRedirectTarget;

  test('旧域名 301 到新域名首页时保留原路径与查询串', () {
    final current = Uri.parse('https://www.src-a-old.example/222/');
    final next = Uri.parse('https://www.src-a.example/');
    expect(
      migrate(current, next, 301).toString(),
      'https://www.src-a.example/222/',
    );

    final search = Uri.parse('https://www.src-a-old.example/i/sor.aspx?key=%E8%83%A1');
    final home = Uri.parse('https://www.src-a.example/');
    expect(
      migrate(search, home, 301).toString(),
      'https://www.src-a-old.example/i/sor.aspx?key=%E8%83%A1'.replaceFirst(
        'www.src-a-old.example',
        'www.src-a.example',
      ),
    );
  });

  test('302/307 与同域名、带路径的跳转都不改', () {
    final current = Uri.parse('https://a.com/222/');
    final home = Uri.parse('https://b.com/');
    expect(migrate(current, home, 302).toString(), 'https://b.com/');
    expect(migrate(current, home, 307).toString(), 'https://b.com/');

    final sameHost = Uri.parse('https://a.com/');
    expect(migrate(current, sameHost, 301).toString(), 'https://a.com/');

    final withPath = Uri.parse('https://b.com/book/222/');
    expect(migrate(current, withPath, 301).toString(), 'https://b.com/book/222/');

    final rootCurrent = Uri.parse('https://a.com/');
    expect(migrate(rootCurrent, home, 301).toString(), 'https://b.com/');
  });
}
