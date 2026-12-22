import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tv_channels/data.dart';
import 'package:tv_channels/theme.dart';

const _w = 40, _h = 20;
const _clear = Color(0x00000000), _black = Color(0xFF000000), _white = Color(0xFFFFFFFF), _red = Color(0xFFBB1919);

Color _plate(Color Function(int x, int y) at) {
  final px = Uint8List(_w * _h * 4);
  for (var y = 0; y < _h; y++) {
    for (var x = 0; x < _w; x++) {
      final v = at(x, y).toARGB32(), i = (y * _w + x) * 4;
      px.setAll(i, [(v >> 16) & 255, (v >> 8) & 255, v & 255, v >> 24]);
    }
  }
  return plateFor(px, _w, _h);
}

void main() {
  // letters on a transparent background: stripes that don't form a solid edge
  Color stripes(int x, Color c) => x % 4 < 2 ? c : _clear;

  test('artwork on a transparent background gets the tile it can be read on', () {
    expect(_plate((x, _) => stripes(x, _black)), lightPlate);
    expect(_plate((x, _) => stripes(x, _white)), raised);
  });

  test('a logo with its own background gives the tile its colour', () {
    bool inside(int x, int y) => x > 15 && x < 25 && y > 5 && y < 15;
    expect(_plate((x, y) => inside(x, y) ? _white : _red), _red);
    // also inside transparent margins, and with rounded corners
    bool box(int x, int y) => x >= 5 && x < 35 && y >= 2 && y < 18 && !((x == 5 || x == 34) && (y == 2 || y == 17));
    expect(_plate((x, y) => !box(x, y) ? _clear : (inside(x, y) ? _white : _red)), _red);
  });

  test('a one-colour frame around nothing is not a background', () {
    // INC TV: dark green frame and letters; a green tile would swallow it
    const green = Color(0xFF024C2A);
    bool frame(int x, int y) => x < 3 || x >= _w - 3 || y < 3 || y >= _h - 3;
    expect(_plate((x, y) => frame(x, y) || (y == 10 && x.isEven) ? green : _clear), lightPlate);
    expect(_plate((_, _) => green), lightPlate, reason: 'a solid block still has to be visible');
  });

  test('a picture running into the edge is not a background colour', () {
    expect(_plate((x, _) => x < _w / 2 ? _white : _black), anyOf(raised, lightPlate));
    expect(_plate((_, _) => _clear), raised);
  });
}
