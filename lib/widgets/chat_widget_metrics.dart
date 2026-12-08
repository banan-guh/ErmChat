import 'package:material_ui/material_ui.dart';

import 'chrome_menu_button.dart';
import 'tabbed_layout.dart';

// Shared metrics for the cutout and its cards: the cutout draws the collapse control
// and cards reserve space, so both use these.
const double chatWidgetInset = TabbedLayout.cardInset;
const double chatWidgetControlSize = kChromeMenuSize;
const double chatWidgetControlRight = chatWidgetInset;
const double chatWidgetControlsWidth = chatWidgetControlRight + chatWidgetControlSize;

final chatWidgetControlStyle = IconButton.styleFrom(
  fixedSize: const Size.square(chatWidgetControlSize),
  minimumSize: Size.zero,
  padding: EdgeInsets.zero,
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
);
