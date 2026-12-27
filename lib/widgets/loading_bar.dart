import 'package:flutter/widgets.dart';
import 'package:wallet_ui/wallet_ui.dart';

/// A muted bar in place of an amount that is still loading, as wide as
/// [sample] in [style] and as high as its letters. It takes the room the text
/// would, so nothing moves when the amount arrives.
///
/// [sample] is never read out; the caller says "Loading" where that helps.
class LoadingBar extends StatelessWidget {
  const LoadingBar(this.sample, {super.key, required this.style});

  final String sample;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final resolved = DefaultTextStyle.of(context).style.merge(style);
    final height = MediaQuery.textScalerOf(context).scale(resolved.fontSize ?? 14);
    return ExcludeSemantics(
      child: Stack(
        alignment: Alignment.center,
        children: [
          Visibility.maintain(visible: false, child: Text(sample, style: style, maxLines: 1)),
          Positioned.fill(
            child: Center(
              child: Container(
                height: height,
                decoration: BoxDecoration(
                  color: BrandColors.surfaceMuted,
                  borderRadius: BorderRadius.circular(height / 2),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
