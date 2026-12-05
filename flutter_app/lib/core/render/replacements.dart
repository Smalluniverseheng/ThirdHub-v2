// file: lib/core/render/replacements.dart
import 'package:flutter/widgets.dart';

/// A background-color replacement for Opacity on a plain colored surface.
///
/// Use this when only the surface color needs alpha and that alpha can be baked
/// into [color]. This removes the Opacity compositing layer; ColoredBox paints
/// the color directly. The cost is that [child] is not made translucent and no
/// group alpha is applied to the subtree.
///
/// Keep real Opacity when the entire composed subtree, including text and
/// images, must fade together. If children need independent opacity, either
/// bake alpha into each child's own solid colors or retain real transparency;
/// a single background color cannot express those relationships.
class OpaqueOpacity extends StatelessWidget {
  const OpaqueOpacity({
    super.key,
    required this.color,
    this.child,
  });

  /// The final color, including its alpha channel.
  final Color color;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: color,
      child: child,
    );
  }
}

/// Displays a pre-blurred image instead of filtering the live backdrop.
///
/// This removes the BackdropFilter/ImageFiltered offscreen pass while scrolling.
/// The cost is an image asset, its decoded memory, and a static result: changes
/// behind this widget will not be re-blurred. It is suitable only when that
/// static-background trade-off is acceptable.
class BlurlessBackdrop extends StatelessWidget {
  const BlurlessBackdrop({
    super.key,
    required this.image,
    this.child,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.center,
    this.semanticLabel,
  });

  /// An image whose blur or other filter has already been rendered.
  final ImageProvider<Object> image;
  final Widget? child;
  final BoxFit fit;
  final AlignmentGeometry alignment;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final background = Image(
      image: image,
      fit: fit,
      alignment: alignment,
      gaplessPlayback: true,
      semanticLabel: semanticLabel,
      excludeFromSemantics: semanticLabel == null,
    );
    final content = child;
    if (content == null) {
      return background;
    }
    return Stack(
      children: <Widget>[
        Positioned.fill(child: background),
        content,
      ],
    );
  }
}

/// Applies a solid srcATop tint without ShaderMask or an offscreen shader pass.
///
/// ColorFiltered uses a per-pixel color filter and preserves the child's alpha;
/// transparent areas remain transparent. The cost is that gradients, animated
/// shaders, and arbitrary blend modes are not supported. For a plain colored
/// surface with no pixels to tint, [OpaqueOpacity] is the cheaper choice.
class ShaderlessTint extends StatelessWidget {
  const ShaderlessTint({
    super.key,
    required this.color,
    required this.child,
  });

  final Color color;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ColorFiltered(
      colorFilter: ColorFilter.mode(color, BlendMode.srcATop),
      child: child,
    );
  }
}
