package render

import (
	"github.com/chromedp/cdproto/page"
)

// printParams builds the Page.printToPDF request.
//
// The complete protocol 1.3 parameter set is: landscape, displayHeaderFooter,
// printBackground, scale, paperWidth/Height, margin{Top,Bottom,Left,Right},
// pageRanges, header/footerTemplate, preferCSSPageSize, transferMode,
// generateTaggedPDF, generateDocumentOutline. There is nothing else, and in
// particular there is no DPI parameter — Chromium hardcodes print DPI to 72
// (kPointsPerInch) in pdf_print_utils.cc.
//
// Booleans and margins are pointers in the protocol types: nil leaves the field
// out and Chromium applies its own default, which for a margin is 1cm, not zero.
func (n *Normalized) printParams() page.PrintToPDFParams {
	return page.PrintToPDFParams{
		Landscape: new(n.Landscape),
		// Chromium defaults printBackground to false, which silently drops every
		// background-color and background-image. wkhtmltopdf painted them, so
		// defaulting this to true is what keeps existing output recognisable.
		PrintBackground: new(n.PrintBackground),
		Scale:           n.Scale,
		PaperWidth:      n.PaperWidth,
		PaperHeight:     n.PaperHeight,
		MarginTop:       new(n.MarginTop),
		MarginBottom:    new(n.MarginBottom),
		MarginLeft:      new(n.MarginLeft),
		MarginRight:     new(n.MarginRight),
		PageRanges:      n.PageRanges,
		// Our resolved paper size wins over any @page rule in the document.
		PreferCSSPageSize:   new(false),
		DisplayHeaderFooter: new(false),
		TransferMode:        page.PrintToPDFTransferModeReturnAsBase64,
	}
}
