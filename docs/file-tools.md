# Local image and PDF tools

Open **Files** in the hover notch or **File tools** in Settings. Agents remain the main/default notch view. No menu bar icon or desktop widget is added. The feature can be disabled in Settings → Features.

Choose or drop images/PDFs, choose the output format and destination, then convert. Each completed batch appears in a new, uniquely named folder. Failed batches remove their staging output. Original files and earlier batches are never overwritten. A drag begun in Finder plus **Shift** reveals format targets near the pointer; dropping onto a target opens Files and starts conversion, asking for a destination on first use. The standard file picker is the keyboard-accessible alternative.

## First-build scope

- Image inputs supported by this Mac's native ImageIO decoder; PNG, JPEG, HEIC and TIFF outputs when their native encoder is available.
- Preserve original pixel size or cap the longest edge; JPEG/HEIC quality controls.
- Combine images and existing PDF pages into one PDF in list order. Existing PDF pages are copied rather than rasterized.
- Export every PDF page as an image at 72, 150 or 300 DPI, with an optional size cap. Rotation and annotations are rendered by PDFKit.
- Extract selectable PDF text into UTF-8 files. Scanned pages without selectable text report that OCR is required.
- Copy input paths or add inputs to the existing file shelf.

Processing uses AppKit, ImageIO and PDFKit locally. No service, upload, new dependency, or borrowed competitor code is involved. Public [Tangerine](https://tangerineformac.com/) behavior informed the drag-to-format interaction; this is an original, smaller implementation.

## Limits

Image output uses the first frame/page of an image source and omits source metadata. JPEG transparency is flattened onto white. PDF text export is not OCR and does not preserve document layout. Locked or copy-restricted PDFs are refused. Image-backed PDF pages are sized to at most 612 points wide; existing PDF pages keep their own geometry. Raster output is limited to 40 megapixels per image/page to bound memory; select a smaller edge/DPI for large documents. PDF merging still requires memory proportional to the combined document. There is no mid-batch cancellation; quitting during export may leave an unpublished hidden staging folder in the chosen output directory.

No video, audio, office documents, archives, annotation editor, OCR, or complete Tangerine parity is claimed.

## Verification

```
/tmp/mac-utils-build/debug/MacUtils --files-selftest
/tmp/mac-utils-build/debug/MacUtils --agent-preview /tmp/mac-utils-agent-previews
```

The selfcheck creates disposable synthetic images and PDFs and verifies all advertised native image encoder round trips, image resizing, unique repeat exports, ordered PDF merging, page export, rotated dimensions and retained colored content, locked-PDF refusal, selectable-text extraction, failure cleanup, and byte-for-byte original preservation. HEIC requires macOS hardware services, so the complete encoder check runs outside the restricted command sandbox. Empty/ready/error/success native light/dark fixtures are included in the existing preview command. Finder's global Shift-drag interaction, destination picker, full VoiceOver navigation, and unusual/very large third-party documents still need a manual desktop pass.
