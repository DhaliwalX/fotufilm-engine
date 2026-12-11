// Emscripten glue and WASM must come from the same export. Relative URLs otherwise
// discard the module's query string and can reuse an older cached binary.
export function runtimeAssetUrl(name, base, location, revision) {
  const url = new URL(base + name, location)
  if (revision) url.searchParams.set('v', revision)
  return url.href
}

export function relatedAssetUrl(name, parent) {
  const url = new URL(name, parent)
  const revision = new URL(parent).searchParams.get('v')
  if (revision) url.searchParams.set('v', revision)
  return url.href
}

export function supportsWebgpuRuntime(gpu, wasm) {
  return !webgpuRuntimeShortfall(gpu, wasm)
}

/** What this context lacks to run the WebGPU module, in words, or null when it lacks nothing. */
export function webgpuRuntimeShortfall(gpu, wasm) {
  if (!gpu) return 'no WebGPU here (navigator.gpu is missing)'
  if (typeof wasm?.Suspending !== 'function' || typeof wasm?.promising !== 'function')
    return 'no WebAssembly JSPI here (WebAssembly.Suspending and promising)'
  return null
}

const adapterShortfalls = new WeakMap()
/**
 * Resolves why `gpu` has no adapter worth developing on, in words, or null when it has one. The
 * answer is kept for `gpu`, except a failed request, which is asked again next time. A fallback
 * adapter (software, such as SwiftShader in a browser without GPU access) would develop slower than
 * the CPU's own kernels, and take minutes to compile them.
 */
export function webgpuAdapterShortfall(gpu) {
  if (!gpu) return Promise.resolve('no WebGPU here (navigator.gpu is missing)')
  let answer = adapterShortfalls.get(gpu)
  if (answer) return answer
  let failed = false
  answer = (async () => {
    try {
      const adapter = await gpu.requestAdapter()
      if (!adapter) return 'WebGPU offers no adapter here'
      const info = adapter.info ?? {}
      if (info.isFallbackAdapter ?? adapter.isFallbackAdapter)
        return `the only WebGPU adapter is a software one (${[info.vendor, info.architecture].filter(Boolean).join(' ') || 'a fallback adapter'}), slower than the CPU`
      return null
    } catch (error) {
      failed = true
      return `asking WebGPU for an adapter failed (${error?.message ?? error})`
    }
  })()
  adapterShortfalls.set(gpu, answer)
  return answer.finally(() => {
    if (failed && adapterShortfalls.get(gpu) === answer) adapterShortfalls.delete(gpu)
  })
}

export function createRuntimeLoader(resolveUrl, importModule = url => import(/* @vite-ignore */ url)) {
  const promises = new Map(), aborted = new WeakSet()
  return {
    load(kind) {
      if (!promises.has(kind)) {
        let module
        const url = resolveUrl(kind)
        const promise = importModule(url).then(({ default: factory }) => factory({
          locateFile: name => relatedAssetUrl(name, url),
          onAbort() {
            if (module) aborted.add(module)
            promises.delete(kind)
          },
        })).then(value => (module = value)).catch(error => {
          promises.delete(kind)
          throw error
        })
        promises.set(kind, promise)
      }
      return promises.get(kind)
    },
    forget(kind) { promises.delete(kind) },
    wasAborted(module) { return aborted.has(module) },
  }
}
