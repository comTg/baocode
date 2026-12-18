import 'package:baocode/kernel/qoder/qoder_edition.dart';
import 'package:baocode/kernel/qoder/qoder_transport_io.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('each edition has its own token usage exposure variable', () {
    expect(QoderEdition.global.usageVariable, 'QODER_EXPOSE_TOKEN_USAGE');
    expect(QoderEdition.cn.usageVariable, 'QODERCN_EXPOSE_TOKEN_USAGE');
  });

  test('ACP children expose only their own edition and keep user choices', () {
    const base = {
      'PATH': '/bin',
      'QODER_PERSONAL_ACCESS_TOKEN': 'global-token',
      'QODERCN_PERSONAL_ACCESS_TOKEN': 'cn-token',
      'QODER_EXPOSE_TOKEN_USAGE': '0',
      'QODERCN_EXPOSE_TOKEN_USAGE': '1',
    };
    final global = qoderAcpEnvironment(
      base,
      QoderEdition.global,
      windows: true,
    );
    expect(global['QODER_EXPOSE_TOKEN_USAGE'], '0');
    expect(global['QODER_PERSONAL_ACCESS_TOKEN'], 'global-token');
    expect(global.keys, isNot(contains('QODERCN_PERSONAL_ACCESS_TOKEN')));
    expect(global.keys, isNot(contains('QODERCN_EXPOSE_TOKEN_USAGE')));

    final cn = qoderAcpEnvironment(base, QoderEdition.cn, windows: false);
    expect(cn['QODERCN_EXPOSE_TOKEN_USAGE'], '1');
    expect(cn['QODERCN_PERSONAL_ACCESS_TOKEN'], 'cn-token');
    expect(cn.keys, isNot(contains('QODER_PERSONAL_ACCESS_TOKEN')));
    expect(cn.keys, isNot(contains('QODER_EXPOSE_TOKEN_USAGE')));

    final explicitCnOff = qoderAcpEnvironment(
      {...base, 'QODERCN_EXPOSE_TOKEN_USAGE': '0'},
      QoderEdition.cn,
      windows: false,
    );
    expect(explicitCnOff['QODERCN_EXPOSE_TOKEN_USAGE'], '0');
  });

  test('missing exposure variables are added as enabled', () {
    expect(qoderAcpEnvironment(const {'PATH': '/bin'}, QoderEdition.global), {
      'PATH': '/bin',
      'QODER_EXPOSE_TOKEN_USAGE': '1',
    });
    expect(qoderAcpEnvironment(const {}, QoderEdition.cn, windows: false), {
      'QODERCN_EXPOSE_TOKEN_USAGE': '1',
    });
  });

  test('windows names match case-insensitively and keep the user key', () {
    final preserved = qoderAcpEnvironment(
      const {'qoder_expose_token_usage': '0'},
      QoderEdition.global,
      windows: true,
    );
    expect(preserved, {'qoder_expose_token_usage': '0'});
    final added = qoderAcpEnvironment(
      const {'path': r'C:\bin'},
      QoderEdition.global,
      windows: true,
    );
    expect(added['QODER_EXPOSE_TOKEN_USAGE'], '1');
    expect(
      added.keys.where((k) => k.toLowerCase() == 'qoder_expose_token_usage'),
      ['QODER_EXPOSE_TOKEN_USAGE'],
    );
  });
}
