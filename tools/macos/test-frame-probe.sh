#!/bin/sh
# Exercise the compiled bridge probe on synthetic Metal textures without Wine.
set -eu
cd "$(dirname "$0")/../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
awk '/^\/\/ The unix side/{on=1} /^OBJC$/{exit} on' tools/macos/metal-bridge.sh > "$dir/probe.m"
cat >> "$dir/probe.m" <<'OBJC'
int main(void) { @autoreleasepool {
    device = MTLCreateSystemDefaultDevice();
    if (!device) return 1;
    queue = [device newCommandQueue];
    fence = [device newFence];
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:32 height:32 mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> tex = [device newTextureWithDescriptor:d];
    float pixels[32][32];
    for (int y=0; y<32; y++) for (int x=0; x<32; x++)
        pixels[y][x] = x < 16 ? 0 : (y < 16 ? NAN : 1);
    [tex replaceRegion:MTLRegionMake2D(0,0,32,32) mipmapLevel:0 withBytes:pixels bytesPerRow:sizeof(pixels[0])];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    probe_texture(cb, tex, 32, 32, "disabled");
    atomic_store(&probe_enabled, 1);
    probe_interval = 119;
    probe_texture(cb, tex, 32, 32, "between");
    probe_interval++;
    probe_texture(cb, tex, 32, 32, "full");
    probe_texture(cb, tex, 16, 16, "crop");
    atomic_store(&probe_enabled, 2);
    remember_probe_input(tex, tex, 32, 32);
    id<MTLTexture> other = [device newTextureWithDescriptor:d];
    u64 attachments[40] = {(u64)(__bridge void *)other};
    probe_boundary(cb, "unrelated", attachments);
    attachments[0] = (u64)(__bridge void *)tex;
    for (unsigned value = 0; value < 2; value++) {
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = tex;
        pass.colorAttachments[0].loadAction = MTLLoadActionClear;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        pass.colorAttachments[0].clearColor = MTLClearColorMake(1-value, 0, 0, 1);
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
        [enc waitForFence:fence beforeStages:MTLRenderStageFragment];
        [enc updateFence:fence afterStages:MTLRenderStageFragment];
        [enc endEncoding];
        probe_boundary(cb, "after-render-store", attachments);
    }
    probe_texture(cb, tex, 32, 32, "temporal-input");
    [cb commit];
    [cb waitUntilCompleted];
    return cb.status != MTLCommandBufferStatusCompleted;
} }
OBJC
/usr/bin/clang -fobjc-arc -mmacosx-version-min=15.0 "$dir/probe.m" -o "$dir/probe" \
    -framework Metal -framework MetalFX -framework QuartzCore -framework AppKit -framework GameController -framework Foundation
"$dir/probe" 2> "$dir/log" || { cat "$dir/log"; exit 1; }
cat "$dir/log"
grep -q 'stage=full lit=64/256 nonfinite=64$' "$dir/log"
grep -q 'stage=crop lit=0/256 nonfinite=0$' "$dir/log"
awk '/stage=after-render-store|stage=temporal-input/ { if (!n++) id=$5; if ($5 != id) exit 1;
    if (/seq=3 .*stage=after-render-store lit=256\/256/) white++;
    if (/seq=4 .*stage=after-render-store lit=0\/256/) black++;
    if (/seq=5 .*stage=temporal-input lit=0\/256/) input++; } END { if (white!=1 || black!=1 || input!=1) exit 1 }' "$dir/log"
[ "$(grep -c 'frame-probe' "$dir/log")" = 5 ]
