import 'package:flutter/material.dart';

import 'design_tokens.dart';

/// The small grey bar at the top of a sheet, showing it can be dragged.
class SheetGrabber extends StatelessWidget {
  const SheetGrabber({super.key, this.width = 32});

  final double width;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        width: width,
        height: 4,
        decoration: BoxDecoration(
          color: Colors.grey.shade400,
          borderRadius: BorderRadius.circular(Radii.small),
        ),
      ),
    );
  }
}
