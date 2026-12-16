// Startup preparation for the single-source Slang/Vogel WebGPU browser editor.
// Initializes Vogel WebGPU directly (zero legacy Halide worker or 11-family shader warmup).
export async function prepareEditor(renderer, report = () => {}) {
  report({
    value: 15,
    label: "Loading Vogel WebGPU engine",
    done: false,
  });
  await renderer.prepare((state) => {
    report({
      value: Math.min(95, Math.max(20, state?.value ?? 50)),
      label: state?.label || "Loading Vogel WebGPU engine",
      done: false,
    });
  });
  report({
    value: 100,
    label: "Ready",
    done: true,
  });
}
