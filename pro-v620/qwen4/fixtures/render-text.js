// Render a text file as a dark-terminal PNG (Menlo 15), for probe.py's image probe. macOS only:
//   osascript -l JavaScript render-text.js "$PWD/terminal-failure.txt" "$PWD/terminal-failure.png"
ObjC.import('AppKit');
function run(argv) {
  const txt = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null);
  const font = $.NSFont.fontWithNameSize('Menlo', 15);
  const attrs = $.NSDictionary.dictionaryWithObjectsForKeys(
    $([font, $.NSColor.colorWithSRGBRedGreenBlueAlpha(0.86, 0.87, 0.85, 1)]),
    $([$.NSFontAttributeName, $.NSForegroundColorAttributeName]));
  const sz = txt.sizeWithAttributes(attrs);
  const W = Math.ceil(sz.width) + 40, H = Math.ceil(sz.height) + 40;
  const rep = $.NSBitmapImageRep.alloc.initWithBitmapDataPlanesPixelsWidePixelsHighBitsPerSampleSamplesPerPixelHasAlphaIsPlanarColorSpaceNameBytesPerRowBitsPerPixel(
    null, W, H, 8, 4, true, false, $.NSDeviceRGBColorSpace, 0, 0);
  $.NSGraphicsContext.saveGraphicsState;
  $.NSGraphicsContext.setCurrentContext($.NSGraphicsContext.graphicsContextWithBitmapImageRep(rep));
  $.NSColor.colorWithSRGBRedGreenBlueAlpha(0.12, 0.12, 0.14, 1).setFill;
  $.NSRectFill($.NSMakeRect(0, 0, W, H));
  txt.drawAtPointWithAttributes($.NSMakePoint(20, 20), attrs);
  $.NSGraphicsContext.restoreGraphicsState;
  const png = rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $());
  png.writeToFileAtomically(argv[1], true);
  return W + 'x' + H;
}
