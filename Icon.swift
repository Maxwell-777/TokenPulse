import AppKit
let dir=URL(fileURLWithPath:CommandLine.arguments[1])
try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
for n in [16,32,128,256,512] {
    for scale in [1,2] {
        let px=n*scale
        let rep=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:px,pixelsHigh:px,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:rep)
        let ctx=NSGraphicsContext.current!.cgContext
        ctx.scaleBy(x:CGFloat(px)/512,y:CGFloat(px)/512)
        let box=NSBezierPath(roundedRect:NSRect(x:44,y:44,width:424,height:424),xRadius:100,yRadius:100)
        NSGradient(starting:NSColor(srgbRed:0.06,green:0.27,blue:0.31,alpha:1),ending:NSColor(srgbRed:0.02,green:0.09,blue:0.13,alpha:1))!.draw(in:box,angle:300)
        ctx.setLineCap(.round);ctx.setLineJoin(.round);ctx.setLineWidth(30)
        ctx.setStrokeColor(NSColor(srgbRed:0.32,green:0.95,blue:0.81,alpha:1).cgColor)
        ctx.addLines(between:[CGPoint(x:97,y:246),CGPoint(x:164,y:246),CGPoint(x:208,y:368),CGPoint(x:267,y:144),CGPoint(x:321,y:303),CGPoint(x:353,y:246),CGPoint(x:415,y:246)])
        ctx.strokePath()
        NSGraphicsContext.restoreGraphicsState()
        let file = "icon_\(n)x\(n)" + (scale==2 ? "@2x":"") + ".png"
        try rep.representation(using:.png,properties:[:])!.write(to:dir.appendingPathComponent(file))
    }
}
