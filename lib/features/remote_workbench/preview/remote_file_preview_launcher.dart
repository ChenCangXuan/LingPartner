/// 应用内全场景 12 格式文件直览统一入口与跨波次稳定契约（供 W2-B 聊天流、W3 工作台驾驶舱与文件树调用）。
library;

export '../models/remote_file_preview_request.dart' show PreviewEntryRequest;
export 'code_syntax_highlighter.dart'
    show
        buildHighlightedCodeSpan,
        buildPartnerHighlightTheme,
        normalizeHighlightLanguage,
        previewLanguageForPath,
        tryHighlightWithReHighlight;
export 'html_svg_mermaid_preview.dart'
    show
        MermaidPreviewPage,
        SvgPreviewBackdrop,
        WebPreviewPane,
        buildMermaidPreviewHtml,
        buildSvgPreviewHtml,
        kMermaidScriptUrls;
export 'webview_guard.dart'
    show
        WebViewGuard,
        WebViewGuardState,
        buildGuardedUserScripts,
        buildGuardedWebViewSettings,
        evaluateWebViewSubresourceRequest,
        kBlockFileInputScriptSource;
export 'image_media_preview_pane.dart'
    show DarkroomImagePreviewPane, MediaPreviewPane;
export 'native_media_player_client.dart'
    show
        NativeMediaHandle,
        NativeMediaPlaybackState,
        NativeMediaPlayerClient;
export 'image_snapshots.dart'
    show ImageSnapshotMissing, ImageSnapshotTooLarge, ImageSnapshots;
export 'page_server.dart' show PageServer, PageServerFetch, parseByteRange;
export 'pdf_pages_client.dart'
    show
        PdfDocumentDescriptor,
        PdfPageMetric,
        PdfPagesClient,
        PreviewFileActionsChannel;
export 'pdf_preview_pane.dart' show PdfPreviewPane;
export 'preview_format_classifier.dart'
    show
        PreviewFormat,
        classifyPreviewFormat,
        extractMermaidBlocks,
        formatPreviewFileSize,
        previewBaseName,
        previewExtensionOf,
        previewMimeTypeOf,
        stripYamlFrontMatter;
export 'remote_file_preview_page.dart' show RemoteFilePreviewLauncher, RemoteFilePreviewPage;
export 'sheet_table_pane.dart' show SheetTablePane;
export 'spreadsheet_parser.dart'
    show
        SheetFormatException,
        SheetGrid,
        decodeTableText,
        parseDelimited,
        parseDelimitedInBackground,
        parseXlsx,
        parseXlsxInBackground;
export 'text_markdown_preview_pane.dart'
    show MarkdownPreviewPane, TextCodePreviewPane;
export 'zip_archive_pane.dart' show ZipArchivePane;
export 'zip_archive_reader.dart'
    show
        ZipArchiveEntry,
        ZipListingException,
        ZipReadAt,
        ZipTreeItem,
        listZipDirectoryChildren,
        parseZipDirectory,
        readZipListing,
        searchZipEntries;
