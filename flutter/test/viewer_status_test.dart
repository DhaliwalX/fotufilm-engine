import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/ui/workspace/viewer_status.dart';

void main() {
  test('the status names what the develop ran on', () {
    expect(developedOn('Vogel/Vulkan'), 'Vulkan');
    expect(developedOn('Vogel/Metal'), 'Metal');
    expect(developedOn('Halide/CUDA'), 'CUDA');
    expect(developedOn('Halide/CPU'), 'CPU');
    expect(developedOn('webgpu'), 'WebGPU');
    expect(developedOn(null), '');
  });
}
