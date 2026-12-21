import 'dart:io';

import 'package:bao_agent/src/config/extensions.dart';
import 'package:bao_agent/src/config/paths.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('plugin-skills-'));
  tearDown(() => root.deleteSync(recursive: true));

  void skill(String folder, String name) {
    final file = File(p.join(root.path, folder, 'SKILL.md'));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync('---\nname: $name\ndescription: $name\n---\nBody');
  }

  List<String> skills({List<Plugin> plugins = const []}) => [
    for (final command in loadPromptCommands(
      paths: AgentPaths(
        home: p.join(root.path, 'home'),
        configDir: p.join(root.path, 'home', '.claude'),
      ),
      cwd: p.join(root.path, 'home', 'project'),
      plugins: plugins,
    ))
      if (command.isSkill) command.name,
  ];

  test('a plugin path that is a skill\'s own folder is that skill', () {
    skill('kit/implement', 'implement');
    // What a skill keeps beside its SKILL.md is not a skill of its own.
    skill('kit/implement/references', 'reference');
    skill('kit/more/plan', 'plan');
    skill('kit/skills/lint', 'lint');

    expect(
      skills(
        plugins: [
          Plugin(
            id: 'kit@market',
            name: 'kit',
            root: p.join(root.path, 'kit'),
            manifest: const {
              'skills': ['./implement', './more'],
            },
          ),
        ],
      ),
      unorderedEquals(['kit:lint', 'kit:implement', 'kit:plan']),
    );
  });

  test('a stray SKILL.md among the user\'s skills hides none of them', () {
    skill('home/.claude/skills', 'stray');
    skill('home/.claude/skills/review', 'review');

    expect(skills(), ['review']);
  });
}
