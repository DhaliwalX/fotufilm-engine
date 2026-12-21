import CoreVideo
import FlutterMacOS
import Metal
import QuartzCore

/// One of the presenter's layers on screen: its own Metal layer, placed by Flutter as a platform
/// view, so the picture keeps the engine's Display P3 and, on a screen with EDR, the light above
/// SDR white that an extended-range frame carries. Flutter's own window is sRGB and standard range.
/// It takes no clicks: the editor's gestures over the photograph stay Flutter's.
final class PhotoLayerView: NSView {
  let layerName: String
  private let metal = CAMetalLayer()
  private let drawer: PhotoLayerDrawer
  private var lastMix: Float = 0
  /// What the layer shows now. Held, so its pool cannot write another frame into the buffer.
  private var drawn: (edited: CVPixelBuffer, original: CVPixelBuffer?)?
  private var superlayerObservation: NSKeyValueObservation?
  var onHostTransaction: ((PhotoLayerView) -> Void)?

  init(layer: String, drawer: PhotoLayerDrawer) {
    layerName = layer
    self.drawer = drawer
    super.init(frame: .zero)
    metal.device = drawer.device
    metal.framebufferOnly = true
    metal.isOpaque = false
    // The drawable is the frame's own size; the layer scales it to the view, as Flutter's
    // texture was scaled.
    metal.contentsGravity = .resize
    metal.magnificationFilter = .linear
    metal.minificationFilter = .linear
    metal.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
    metal.presentsWithTransaction = true
    metal.isHidden = true
    wantsLayer = true
  }

  required init?(coder: NSCoder) { nil }

  deinit {
    superlayerObservation?.invalidate()
  }

  override func makeBackingLayer() -> CALayer { metal }

  override var wantsUpdateLayer: Bool { true }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  /// True while this view is visibly presenting an extended-range (EDR) Metal drawable.
  var isExtendedDynamicRangeActive: Bool {
    !metal.isHidden && metal.wantsExtendedDynamicRangeContent
  }

  override var frame: NSRect {
    didSet {
      updateMagnificationFilter()
      onHostTransaction?(self)
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    syncDisplayScale()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    syncDisplayScale()
  }

  private func syncDisplayScale() {
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
    if metal.contentsScale != scale {
      metal.contentsScale = scale
    }
    updateMagnificationFilter()
  }

  /// Uses crisp nearest-neighbor magnification when the zoomed `detail` layer magnifies native
  /// pixels past 1.5× physical screen pixels (e.g. 200%–800% pixel inspection), while keeping
  /// `.linear` at <= 100% and on `preview` (including smooth interactive drafts).
  private func updateMagnificationFilter() {
    let scale = Double(metal.contentsScale)
    let viewPxW = Double(bounds.width) * scale
    let drawW = Double(metal.drawableSize.width)
    let useNearest = layerName == "detail" && drawW > 0 && viewPxW >= drawW * 1.49
    let wanted: CALayerContentsFilter = useNearest ? .nearest : .linear
    if metal.magnificationFilter != wanted {
      metal.magnificationFilter = wanted
    }
  }

  override func viewDidMoveToSuperview() {
    super.viewDidMoveToSuperview()
    superlayerObservation?.invalidate()
    superlayerObservation = superview?.layer?.observe(\.sublayerTransform, options: [.new]) {
      [weak self] _, _ in
      guard let self else { return }
      self.onHostTransaction?(self)
    }
  }

  /// Current 2×2 linear part of the enclosing Flutter mutator container's `sublayerTransform`
  /// (`m11, m12, m21, m22`), matching Dart's `Matrix4` storage `[0, 1, 4, 5]`.
  var hostLinearTransform: (m11: Double, m12: Double, m21: Double, m22: Double) {
    guard let t = superview?.layer?.sublayerTransform else {
      return (1, 0, 0, 1)
    }
    return (Double(t.m11), Double(t.m12), Double(t.m21), Double(t.m22))
  }

  /// Draws `edited` blended with `original` by `mix` (0 = edited, 1 = original), or hides the
  /// layer for nil. Main thread.
  func show(edited: CVPixelBuffer?, original: CVPixelBuffer? = nil, mix: Float = 0) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    guard let edited else {
      metal.isHidden = true
      lastMix = 0
      drawn = nil
      return
    }
    let effectiveMix: Float = original != nil ? min(max(mix, 0), 1) : 0
    // A frame reaches here when it is developed and again when Dart places it, and a drawable is
    // taken from the few the layer has, waiting on the main thread when none is free.
    if let drawn, drawn.edited === edited, effectiveMix == lastMix,
       effectiveMix == 0 || drawn.original === original {
      return
    }
    if drawer.draw(edited: edited, original: original, mix: effectiveMix, into: metal) {
      metal.isHidden = false
      lastMix = effectiveMix
      drawn = (edited, original)
      syncDisplayScale()
    }
  }

  /// For the development driver.
  func describe() -> [String: Any] {
    let place = window.map { window -> [Double] in
      let rect = convert(bounds, to: nil)
      let top = (window.contentView?.bounds.height ?? 0) - rect.maxY
      return [rect.minX, top, rect.width, rect.height].map(Double.init)
    } ?? []
    return [
      "layer": layerName,
      "hidden": metal.isHidden || isHiddenOrHasHiddenAncestor,
      "compare": Double(lastMix),
      "rect": place,
      "drawable": [Double(metal.drawableSize.width), Double(metal.drawableSize.height)],
      "format": metal.pixelFormat == .rgba16Float ? "rgba16Float" : metal.pixelFormat == .bgra8Unorm ? "bgra8Unorm" : "\(metal.pixelFormat.rawValue)",
      "colorspace": (metal.colorspace?.name as String?) ?? "none",
      "edr": metal.wantsExtendedDynamicRangeContent,
      "headroom": Double(window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1),
    ]
  }
}

/// Copies a frame the engine wrote into a layer's drawable — blending smoothly with its matching
/// original frame on the GPU when comparing — choosing the drawable's format and colour space by
/// the developed frame's: 8-bit Display P3, or half-float extended-linear Display P3 with EDR.
final class PhotoLayerDrawer {
  /// For the development driver (lib/debug/frames_driver.dart): what the drawing cost the main
  /// thread and when each drawable reached the glass. Nil, and nothing noted, without it.
  final class Stats {
    private let lock = NSLock()
    private var drawing: [Double] = []
    private var shown: [Double] = []

    func drew(seconds: Double) { lock.withLock { drawing.append(seconds) } }
    func reached(_ time: Double) { lock.withLock { if time > 0 { shown.append(time) } } }

    /// Milliseconds of each draw, and the milliseconds between drawables shown; then starts over.
    func take() -> [String: Any] {
      lock.withLock {
        defer { drawing = []; shown = [] }
        let times = shown.sorted()
        return ["draws": drawing.map { $0 * 1000 },
                "gaps": zip(times.dropFirst(), times).map { ($0 - $1) * 1000 }]
      }
    }
  }
  let stats: Stats? =
    ProcessInfo.processInfo.environment["FOTUFILM_DRIVER_DIR"] == nil ? nil : Stats()

  private struct BlendParams {
    var mixAmount: Float
    var originalIsSrgb: UInt32
  }

  let device: MTLDevice
  private let queue: MTLCommandQueue
  private let standard: MTLRenderPipelineState
  private let extended: MTLRenderPipelineState
  private let displayP3 = CGColorSpace(name: CGColorSpace.displayP3)
  private let extendedLinearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)

  init?() {
    guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
          let library = try? device.makeLibrary(source: Self.source, options: nil),
          let vertex = library.makeFunction(name: "frame_vertex"),
          let fragment = library.makeFunction(name: "frame_fragment") else { return nil }
    func pipeline(_ format: MTLPixelFormat) -> MTLRenderPipelineState? {
      let descriptor = MTLRenderPipelineDescriptor()
      descriptor.vertexFunction = vertex
      descriptor.fragmentFunction = fragment
      descriptor.colorAttachments[0].pixelFormat = format
      return try? device.makeRenderPipelineState(descriptor: descriptor)
    }
    guard let standard = pipeline(.bgra8Unorm), let extended = pipeline(.rgba16Float) else {
      return nil
    }
    self.device = device
    self.queue = queue
    self.standard = standard
    self.extended = extended
  }

  /// Main thread: the drawable is presented with the transaction that places the view.
  func draw(edited: CVPixelBuffer, original: CVPixelBuffer? = nil, mix: Float = 0,
            into layer: CAMetalLayer) -> Bool {
    let began = CACurrentMediaTime()
    defer { stats?.drew(seconds: CACurrentMediaTime() - began) }
    guard let editedSurface = CVPixelBufferGetIOSurface(edited)?.takeUnretainedValue() else {
      return false
    }
    let width = CVPixelBufferGetWidth(edited), height = CVPixelBufferGetHeight(edited)
    let deep = CVPixelBufferGetPixelFormatType(edited) == kCVPixelFormatType_64RGBAHalf
    let format: MTLPixelFormat = deep ? .rgba16Float : .bgra8Unorm
    if layer.pixelFormat != format || layer.colorspace == nil {
      layer.pixelFormat = format
      layer.colorspace = deep ? extendedLinearP3 : displayP3
      layer.wantsExtendedDynamicRangeContent = deep
    }
    let drawableSize = CGSize(width: width, height: height)
    if layer.drawableSize != drawableSize {
      layer.drawableSize = drawableSize
    }
    guard let editedTexture = makeTexture(from: editedSurface, width: width, height: height,
                                          deep: deep) else {
      return false
    }
    var secondTexture = editedTexture
    var effectiveMix: Float = 0
    var originalIsSrgb: UInt32 = 0
    if mix > 0, let original,
       let originalSurface = CVPixelBufferGetIOSurface(original)?.takeUnretainedValue() {
      let originalDeep = CVPixelBufferGetPixelFormatType(original) == kCVPixelFormatType_64RGBAHalf
      if let originalTexture = makeTexture(from: originalSurface,
                                           width: CVPixelBufferGetWidth(original),
                                           height: CVPixelBufferGetHeight(original),
                                           deep: originalDeep) {
        secondTexture = originalTexture
        effectiveMix = min(max(mix, 0), 1)
        // Extended-range drawables store linear Display P3 while originals are sRGB-encoded P3;
        // decoding original to linear keeps EDR drawables flicker-free across the whole transition.
        originalIsSrgb = (deep && !originalDeep) ? 1 : 0
      }
    }
    guard let drawable = layer.nextDrawable(), let commands = queue.makeCommandBuffer() else {
      return false
    }
    let pass = MTLRenderPassDescriptor()
    pass.colorAttachments[0].texture = drawable.texture
    pass.colorAttachments[0].loadAction = .dontCare
    pass.colorAttachments[0].storeAction = .store
    guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return false }
    encoder.setRenderPipelineState(deep ? extended : standard)
    encoder.setFragmentTexture(editedTexture, index: 0)
    encoder.setFragmentTexture(secondTexture, index: 1)
    var params = BlendParams(mixAmount: effectiveMix, originalIsSrgb: originalIsSrgb)
    encoder.setFragmentBytes(&params, length: MemoryLayout<BlendParams>.stride, index: 0)
    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
    encoder.endEncoding()
    if let stats { drawable.addPresentedHandler { stats.reached($0.presentedTime) } }
    commands.commit()
    commands.waitUntilScheduled()
    drawable.present()
    return true
  }

  private func makeTexture(from surface: IOSurfaceRef, width: Int, height: Int,
                           deep: Bool) -> MTLTexture? {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(
      pixelFormat: deep ? .rgba16Float : .rgba8Unorm, width: width, height: height,
      mipmapped: false)
    descriptor.usage = .shaderRead
    descriptor.storageMode = .shared
    return device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0)
  }

  // One triangle over the drawable; reads texels 1:1 when sizes match and blends smoothly into
  // the original when comparing (with exact sRGB→linear decode when drawing into an EDR layer).
  private static let source = """
  #include <metal_stdlib>
  using namespace metal;

  struct VertexOut {
    float4 position [[position]];
    float2 uv;
  };

  struct BlendParams {
    float mixAmount;
    uint originalIsSrgb;
  };

  vertex VertexOut frame_vertex(uint index [[vertex_id]]) {
    float2 corner = float2((index << 1) & 2, index & 2);
    return VertexOut {
      float4(corner * 2.0 - 1.0, 0.0, 1.0),
      float2(corner.x, 1.0 - corner.y)
    };
  }

  inline float3 srgb_to_linear(float3 c) {
    float3 lo = c / 12.92f;
    float3 hi = pow(max((c + 0.055f) / 1.055f, 0.0f), float3(2.4f));
    return select(hi, lo, c <= 0.04045f);
  }

  fragment float4 frame_fragment(
      VertexOut in [[stage_in]],
      texture2d<float> edited [[texture(0)]],
      texture2d<float> original [[texture(1)]],
      constant BlendParams& params [[buffer(0)]]) {
    constexpr sampler linearSampler(coord::normalized, filter::linear, address::clamp_to_edge);
    uint2 coord = uint2(in.position.xy);
    float4 a = edited.read(coord);
    if (params.mixAmount <= 0.0f) {
      return a;
    }
    bool sameSize = (original.get_width() == edited.get_width()) &&
                    (original.get_height() == edited.get_height());
    float4 b = sameSize ? original.read(coord) : original.sample(linearSampler, in.uv);
    if (params.originalIsSrgb != 0u) {
      b.rgb = srgb_to_linear(b.rgb);
    }
    return mix(a, b, params.mixAmount);
  }
  """
}

/// Makes the layers' views for Flutter's `AppKitView` ("fotufilm/photo-layer", {layer}).
final class PhotoLayerFactory: NSObject, FlutterPlatformViewFactory {
  private let presenter: EnginePresenter

  init(presenter: EnginePresenter) {
    self.presenter = presenter
  }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    let layer = (args as? [String: Any])?["layer"] as? String ?? "preview"
    return presenter.makeView(layer: layer)
  }

  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
    FlutterStandardMessageCodec.sharedInstance()
  }
}
