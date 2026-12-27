import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// SVG icon set sourced from Lucide (ISC License), stored in assets/icons/.
/// Replaces all emoji / kaomoji glyphs used as UI icons.
abstract final class MewIcons {
  static const String _prefix = 'assets/icons/';

  static const String cat = '${_prefix}cat.svg';
  static const String crown = '${_prefix}crown.svg';
  static const String sparkles = '${_prefix}sparkles.svg';
  static const String heart = '${_prefix}heart.svg';
  static const String languages = '${_prefix}languages.svg';
  static const String code = '${_prefix}code-xml.svg';
  static const String snowflake = '${_prefix}snowflake.svg';
  static const String camera = '${_prefix}camera.svg';
  static const String shield = '${_prefix}shield.svg';
  static const String bookOpen = '${_prefix}book-open.svg';
  static const String chefHat = '${_prefix}chef-hat.svg';
  static const String utensils = '${_prefix}utensils.svg';
  static const String broom = '${_prefix}broom.svg';
  static const String star = '${_prefix}star.svg';
  static const String flower = '${_prefix}flower-2.svg';
  static const String flame = '${_prefix}flame.svg';
  static const String lightbulb = '${_prefix}lightbulb.svg';
  static const String brain = '${_prefix}brain-circuit.svg';
  static const String bot = '${_prefix}bot.svg';
  static const String graduationCap = '${_prefix}graduation-cap.svg';
  static const String wand = '${_prefix}wand-sparkles.svg';
  static const String globe = '${_prefix}globe.svg';
  static const String paw = '${_prefix}paw-print.svg';
  static const String coffee = '${_prefix}coffee.svg';
  static const String paperclip = '${_prefix}paperclip.svg';
  static const String image = '${_prefix}image.svg';
  static const String zap = '${_prefix}zap.svg';
  static const String check = '${_prefix}check.svg';
  static const String plus = '${_prefix}plus.svg';
  static const String arrowRight = '${_prefix}arrow-right.svg';
  static const String compass = '${_prefix}compass.svg';
  static const String gem = '${_prefix}gem.svg';
  static const String shieldCheck = '${_prefix}shield-check.svg';
  static const String palette = '${_prefix}palette.svg';
  static const String leaf = '${_prefix}leaf.svg';
  static const String sprout = '${_prefix}sprout.svg';
  static const String rocket = '${_prefix}rocket.svg';
  static const String sun = '${_prefix}sun.svg';

  /// Built-in avatar icon choices (no emoji / kaomoji anywhere in the app).
  static const List<String> avatarChoices = [
    cat,
    crown,
    sparkles,
    heart,
    paw,
    bookOpen,
    code,
    languages,
    snowflake,
    camera,
    shield,
    chefHat,
    utensils,
    broom,
    star,
    flower,
    flame,
    lightbulb,
    brain,
    bot,
    graduationCap,
    wand,
    globe,
    coffee,
    compass,
    gem,
    palette,
    leaf,
    sprout,
    rocket,
  ];

  static Widget icon(
    String asset, {
    double size = 24,
    Color? color,
    Key? key,
  }) =>
      SvgPicture.asset(
        asset,
        key: key,
        width: size,
        height: size,
        colorFilter: color == null ? null : ColorFilter.mode(color, BlendMode.srcIn),
        fit: BoxFit.contain,
      );
}

/// Renders a Lucide SVG for asset paths (`assets/icons/*.svg`), or falls back to
/// [MewIcons.cat] for legacy emoji avatar values so no glyph ever renders.
class MewSvgOrMono extends StatelessWidget {
  const MewSvgOrMono({super.key, required this.asset, this.size = 24, this.color, this.fallback = MewIcons.cat});

  final String asset;
  final double size;
  final Color? color;
  final String fallback;

  @override
  Widget build(BuildContext context) {
    final resolved = asset.startsWith('assets/icons/') && asset.endsWith('.svg') ? asset : fallback;
    return MewIcons.icon(resolved, size: size, color: color);
  }
}
