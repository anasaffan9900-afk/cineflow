import 'package:flutter_test/flutter_test.dart';

import 'package:cineflow_mobile/models/video_item.dart';
import 'package:cineflow_mobile/services/sub_translator.dart';

void main() {
  test('classifyResolution handles widescreen cinema resolutions accurately', () {
    expect(classifyResolution(3840, 1600), '4K');
    expect(classifyResolution(1920, 800), '1080p');
    expect(classifyResolution(1280, 534), '720p');
    expect(classifyResolution(854, 356), '480p');
    expect(classifyResolution(640, 268), '360p');
  });

  test('naturalCompare orders episodes naturally', () {
    final list = ['ep10.mkv', 'ep2.mkv', 'ep1.mkv']..sort(naturalCompare);
    expect(list, ['ep1.mkv', 'ep2.mkv', 'ep10.mkv']);
  });

  test('toNaturalHinglish converts Shuddh Hindi cleanly to spoken Hinglish', () {
    expect(
      SubTranslator.toNaturalHinglish('Aisa nahin hai ki aapko vetan mein badhotari mil rahi hai.'),
      'Aisa nahi hai ki aapko salary me hike mil rahi hai.',
    );
    expect(
      SubTranslator.toNaturalHinglish('Kar men baitho, spashtata acchi hai.'),
      'Car me baitho, clarity acchi hai.',
    );
  });
}
