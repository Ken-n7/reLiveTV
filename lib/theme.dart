import 'package:flutter/material.dart';

// The app is a TV control room: neutral dark walls, and the stations bring the colour
// (tiles take it from each logo, see plateFor). Red is the tally light: it marks what is
// on air right now and nothing else.

const deep = Color(0xFF0F0F10); // navigation, watch page
const bg = Color(0xFF141415);
const card = Color(0xFF19191B); // panels, sheets
const raised = Color(0xFF232325); // tiles, inputs, the active row
const hover = Color(0xFF2E2E31);
const text = Color(0xFFEDEDED);
const text2 = Color(0xFFA1A1A6);
const text3 = Color(0xFF85858B); // captions and icons only
const hairline = Color(0x14EDEDED);
const onAir = Color(0xFFE5484D);
const lightPlate = Color(0xFFE9E9EB); // tile for logos drawn for white pages

const radiusS = 8.0, radiusM = 12.0; // controls; tiles, panels and sheets

const tabular = [FontFeature.tabularFigures()];
const pageTitle = TextStyle(fontSize: 20, fontWeight: FontWeight.w600, color: text);
const sectionTitle = TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: text);
const meta = TextStyle(fontSize: 13, color: text2);

/// Page edge: 16 on phones, 24 on anything wider.
double pageEdge(Size screen) => screen.width < 600 ? 16 : 24;

/// Border for anything focused by keyboard or remote; must read from across a room.
const _focused = BorderSide(color: text, width: 2);
const _focusRing = WidgetStateBorderSide.fromMap({WidgetState.focused: _focused});
const _control = RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(radiusS)));

final appTheme = ThemeData(
  useMaterial3: true,
  brightness: Brightness.dark,
  scaffoldBackgroundColor: bg,
  colorScheme: ColorScheme.fromSeed(
    seedColor: Colors.white,
    brightness: Brightness.dark,
    dynamicSchemeVariant: DynamicSchemeVariant.monochrome,
    surface: bg,
    onSurface: text,
    onSurfaceVariant: text2,
    primary: text,
    onPrimary: deep,
    outline: text3,
    outlineVariant: hairline,
  ),
  appBarTheme: const AppBarTheme(backgroundColor: bg, surfaceTintColor: Colors.transparent),
  focusColor: Colors.white24,
  dividerTheme: const DividerThemeData(color: hairline, space: 1, thickness: 1),
  filledButtonTheme: const FilledButtonThemeData(
    style: ButtonStyle(
      side: _focusRing,
      shape: WidgetStatePropertyAll(_control),
      textStyle: WidgetStatePropertyAll(TextStyle(fontSize: 14, fontWeight: FontWeight.w500)),
    ),
  ),
  textButtonTheme: const TextButtonThemeData(
    style: ButtonStyle(
      side: _focusRing,
      shape: WidgetStatePropertyAll(_control),
      foregroundColor: WidgetStateColor.fromMap({WidgetState.hovered: text, WidgetState.focused: text, WidgetState.any: text2}),
      textStyle: WidgetStatePropertyAll(TextStyle(fontSize: 13, fontWeight: FontWeight.w500)),
      padding: WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
    ),
  ),
  iconButtonTheme: const IconButtonThemeData(
    style: ButtonStyle(side: _focusRing, shape: WidgetStatePropertyAll(_control)),
  ),
  // a chosen filter or source is filled like the primary button; the rest are quiet
  chipTheme: const ChipThemeData(
    showCheckmark: false,
    color: WidgetStateColor.fromMap({WidgetState.selected: text, WidgetState.hovered: hover, WidgetState.any: raised}),
    labelStyle: TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w500,
      color: WidgetStateColor.fromMap({WidgetState.selected: deep, WidgetState.any: text}),
    ),
    side: WidgetStateBorderSide.fromMap({WidgetState.focused: _focused, WidgetState.any: BorderSide(color: hairline)}),
    shape: _control,
  ),
  inputDecorationTheme: const InputDecorationTheme(
    filled: true,
    fillColor: raised,
    isDense: true,
    hintStyle: TextStyle(fontSize: 14, color: text3),
    prefixIconColor: text3,
    suffixIconColor: text2,
    border: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(radiusS)), borderSide: BorderSide.none),
    focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.all(Radius.circular(radiusS)), borderSide: BorderSide(color: text3)),
  ),
  bottomSheetTheme: const BottomSheetThemeData(
    backgroundColor: card,
    surfaceTintColor: Colors.transparent,
    dragHandleColor: text3,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
  ),
  dialogTheme: const DialogThemeData(backgroundColor: card, surfaceTintColor: Colors.transparent),
  popupMenuTheme: const PopupMenuThemeData(color: raised, surfaceTintColor: Colors.transparent, shape: _control),
  listTileTheme: const ListTileThemeData(
    iconColor: text2,
    titleTextStyle: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: text),
    subtitleTextStyle: TextStyle(fontSize: 13, color: text2),
  ),
  navigationRailTheme: const NavigationRailThemeData(
    backgroundColor: deep,
    indicatorColor: raised,
    indicatorShape: _control,
    selectedIconTheme: IconThemeData(color: text, size: 24),
    unselectedIconTheme: IconThemeData(color: text3, size: 24),
    selectedLabelTextStyle: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: text),
    unselectedLabelTextStyle: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: text2),
  ),
  navigationBarTheme: const NavigationBarThemeData(
    height: 64,
    backgroundColor: deep,
    surfaceTintColor: Colors.transparent,
    indicatorColor: raised,
    indicatorShape: _control,
    iconTheme: WidgetStateMapper({WidgetState.selected: IconThemeData(color: text), WidgetState.any: IconThemeData(color: text3)}),
    labelTextStyle: WidgetStateMapper({
      WidgetState.selected: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: text),
      WidgetState.any: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: text2),
    }),
  ),
  progressIndicatorTheme: const ProgressIndicatorThemeData(color: text, linearTrackColor: hairline, linearMinHeight: 2),
  pageTransitionsTheme: const PageTransitionsTheme(
    builders: {
      TargetPlatform.android: FadeForwardsPageTransitionsBuilder(),
      TargetPlatform.linux: FadeForwardsPageTransitionsBuilder(),
      TargetPlatform.windows: FadeForwardsPageTransitionsBuilder(),
    },
  ),
);

/// The tally light: red while the picture is live, grey when it isn't.
class Tally extends StatelessWidget {
  final bool on;
  const Tally({super.key, this.on = true});
  @override
  Widget build(BuildContext context) => Container(
    width: 8,
    height: 8,
    decoration: BoxDecoration(color: on ? onAir : text3, shape: BoxShape.circle),
  );
}

/// How far the programme on air has got.
class AirProgress extends StatelessWidget {
  final double value;
  final bool onTile; // over a logo: a dark edge keeps it visible on red and white tiles
  const AirProgress(this.value, {super.key, this.onTile = false});
  @override
  Widget build(BuildContext context) => Container(
    height: onTile ? 5 : 3,
    padding: EdgeInsets.only(top: onTile ? 2 : 0),
    color: onTile ? bg : hover,
    child: ColoredBox(
      color: hover,
      child: FractionallySizedBox(alignment: AlignmentDirectional.centerStart, widthFactor: value.clamp(0, 1), child: const ColoredBox(color: onAir)),
    ),
  );
}
