#import "stb_image_write";
#import "stb_image";
#import "stb_image_resize";

#import "File_Utilities";
#import "String";
#import "Atomics";
#import "System";
#import "tbx/multithreading";

RGBA8_CHANNEL_COUNT :: 4;
RGBA8_BYTES_PER_PIXEL :: 4;

Texture_Packing_Timing_Log_Proc :: #type (line: string, user_data: *void);
texture_packing_timing_log_proc: Texture_Packing_Timing_Log_Proc;
texture_packing_timing_log_user_data: *void;

Packed_Texture_Creation_Phase :: enum {
    GENERATING_MIPMAPS;
    COMPRESSING;
}

Packed_Texture_Creation_Progress_Proc :: #type (
    phase: Packed_Texture_Creation_Phase,
    completed_work: s64,
    total_work: s64,
    texture_index: int,
    texture_count: int,
    mipmap_level: int,
    mipmap_count: int,
    user_data: *void,
);

packed_texture_creation_cancelled :: inline (cancel_requested: *s64) -> bool {
    return cancel_requested != null && atomic_read(cancel_requested) != 0;
}

texture_packing_timing_log :: (line: string) {
    if texture_packing_timing_log_proc != null {
        texture_packing_timing_log_proc(
            line,
            texture_packing_timing_log_user_data,
        );
    }
}

get_texture_paths :: (directory: string) -> [..] string {
    image_file_paths: [..] string;

    visitor :: (info: *File_Visit_Info, paths: *[..] string) {
        if info.is_directory {
            if info.short_name == "packed_textures" {
                info.descend_into_directory = false;
            }
            return;
        }

        ext := path_extension(info.full_name);
        if ext == "png" || ext == "jpg" || ext == "tga" || ext == "jpeg" {
            normalized_path := copy_string(info.full_name);
            normalize_slashes(normalized_path);
            array_add(paths, normalized_path);
        }
    };

    visit_files(directory, recursive = true, *image_file_paths, visitor, visit_directories = true);

    return image_file_paths;
}

get_texture_paths :: (directories: [] string) -> [..] string {
    result: [..] string;

    for directories {
        paths := get_texture_paths(it);
        for paths array_add(*result, it);
    }

    return result;
}

Texture_Block_To_Pack :: struct { 
    using #as base : Block_To_Pack;

    path: string;
    source_width: int;
    source_height: int;
    
    /*
    todo in the future we might need recursion for when the texture you just packed is an atlas right?
    potentially not though. maybe all we need is a conversion function or something like that.
    */
}

Texture_Page_Packing :: struct {
    packer: Split_Packer;
    blocks: [..] *Texture_Block_To_Pack;
    source_texture_width: int;
    source_texture_height: int;
}

// everything could be unsigned maybe do it later when you're bored and read this comment
// its later and I read this comment and I dont care lol
Texture_Placement :: struct {
    top_left_x: int;
    top_left_y: int;
    w: int;
    h: int;
    path: string;
    page_index: int;
}

#import "Sort";
#import "File";
#import "Math";
#import "tbx/serialize";

MAX_NUM_PACKED_TEXTURES :: 1024;

Packed_Texture_Layout :: struct {
    side_length_px : int; // could be unsigned but probably doesn't matter
    textures: [..] Texture_Placement;
}

// the saved CPU asset contains the finished page pixels and their source placements.
Packed_Textures :: struct {
    // true means every page at every mip is stored as BC3 (DXT5); false means RGBA8.
    compressed: bool;
    texture_placements: [..] Texture_Placement;
    pages: Packed_Texture_Pages;
}

Packed_Texture_Pages_At_Mip_Level :: struct {
    page_side_length_px: s32;
    // all pages are contiguous: RGBA8 texel rows or BC3 block rows, as selected by compressed.
    pixels: [..] u8;
}

Packed_Texture_Pages :: struct {
    // mips[0] is the original resolution; each following entry halves the page dimensions.
    mips: [..] Packed_Texture_Pages_At_Mip_Level;
    page_count_per_mip_level: s32;
}

packed_texture_page_byte_count :: (side_length_px: s32, compressed: bool) -> s64 {
    if compressed {
        blocks_per_axis := (cast(s64) side_length_px + BC3_BLOCK_SIDE_LENGTH_PX - 1)
            / BC3_BLOCK_SIDE_LENGTH_PX;
        return blocks_per_axis * blocks_per_axis * BC3_BYTES_PER_BLOCK;
    }
    return cast(s64) side_length_px * side_length_px * RGBA8_BYTES_PER_PIXEL;
}

// returns a byte offset within the requested mip's pixel buffer.
flatten_index :: (ptp: Packed_Texture_Pages, mip: s32, page: s32, compressed: bool = false) -> s64 {
    assert(mip >= 0 && mip < ptp.mips.count);
    assert(page >= 0 && page < ptp.page_count_per_mip_level);
    level := *ptp.mips[mip];
    assert(level.page_side_length_px > 0);
    page_byte_count := packed_texture_page_byte_count(level.page_side_length_px, compressed);
    return page * page_byte_count;
}

copy_texture_pixels_into_page :: (
    pages: *Packed_Texture_Pages,
    placement: Texture_Placement,
    mipmap_level: s32,
    pixels: *u8,
    width: s32,
    height: s32,
) {
    page_byte_offset := flatten_index(pages.*, mipmap_level, cast(s32) placement.page_index);
    level := *pages.mips[mipmap_level];
    destination_x := placement.top_left_x >> mipmap_level;
    destination_y := placement.top_left_y >> mipmap_level;
    assert(pixels != null && width > 0 && height > 0);
    assert(destination_x >= 0 && destination_y >= 0);
    assert(width <= level.page_side_length_px && height <= level.page_side_length_px);
    assert(destination_x <= level.page_side_length_px - width);
    assert(destination_y <= level.page_side_length_px - height);

    source_row_byte_count := cast(s64) width * RGBA8_BYTES_PER_PIXEL;
    destination_row_byte_count := cast(s64) level.page_side_length_px * RGBA8_BYTES_PER_PIXEL;
    destination := level.pixels.data
        + page_byte_offset
        + destination_y * destination_row_byte_count
        + destination_x * RGBA8_BYTES_PER_PIXEL;
    for row: 0..height - 1 {
        memcpy(
            destination + row * destination_row_byte_count,
            pixels + row * source_row_byte_count,
            source_row_byte_count,
        );
    }
}

deinit :: (ptp: *Packed_Texture_Pages) {
    for *level: ptp.mips array_free(level.pixels);
    array_free(ptp.mips);
    ptp.* = .{};
}


deinit :: (textures: *Packed_Textures) {
    deinit(*textures.pages);
    for *texture: textures.texture_placements {
        if texture.path.count > 0 free(texture.path);
    }
    array_free(textures.texture_placements);
    textures.* = .{};
}

next_power_of_two_for_texture_packing :: (value: int) -> int {
    result := 1;
    while result < value result *= 2;
    return result;
}

packed_textures_match_paths :: (
    textures: *Packed_Textures,
    texture_paths: [] string,
) -> bool {
    if textures.texture_placements.count != texture_paths.count return false;
    for path: texture_paths {
        found := false;
        for texture: textures.texture_placements {
            if texture.path == path {
                found = true;
                break;
            }
        }
        if !found return false;
    }
    return true;
}

packed_textures_valid :: (textures: *Packed_Textures) -> bool {
    if textures.texture_placements.count <= 0
        || textures.texture_placements.count > MAX_NUM_PACKED_TEXTURES return false;
    pages := *textures.pages;
    if pages.page_count_per_mip_level <= 0 || pages.mips.count <= 0 return false;
    side_length_px := pages.mips[0].page_side_length_px;
    if side_length_px <= 0 || side_length_px > 16384
        || (side_length_px & (side_length_px - 1)) != 0 return false;
    maximum_mip_count := 1;
    remaining_side := side_length_px;
    while remaining_side > 1 {
        maximum_mip_count += 1;
        remaining_side /= 2;
    }
    if pages.mips.count > maximum_mip_count return false;
    for level: pages.mips {
        if level.page_side_length_px != side_length_px return false;
        expected_byte_count := packed_texture_page_byte_count(side_length_px, textures.compressed)
            * pages.page_count_per_mip_level;
        if level.pixels.count != expected_byte_count return false;
        side_length_px = max(cast(s32) 1, side_length_px / 2);
    }
    base_side_length_px := pages.mips[0].page_side_length_px;
    for texture: textures.texture_placements {
        if texture.page_index < 0 || texture.page_index >= pages.page_count_per_mip_level return false;
        if texture.w <= 0 || texture.h <= 0
            || texture.w > base_side_length_px || texture.h > base_side_length_px return false;
        if texture.top_left_x < 0 || texture.top_left_y < 0
            || texture.top_left_x > base_side_length_px - texture.w
            || texture.top_left_y > base_side_length_px - texture.h return false;
        // The shader can sample through the final one-texel material mip.
        required_mip_count := 1;
        remaining := min(texture.w, texture.h);
        while remaining > 1 {
            required_mip_count += 1;
            remaining /= 2;
        }
        if pages.mips.count < required_mip_count return false;
    }
    return true;
}

#load "packed_texture_asset.jai";

recommended_texture_pack_side_length :: (
    texture_paths: [] string,
    minimum_side_length: int = 1024,
    maximum_side_length: int = 4096,
) -> int {
    largest_dimension := 0;
    for path: texture_paths {
        w, h, channels: s32;
        if stbi_info(temp_c_string(path), *w, *h, *channels) {
            largest_dimension = max(largest_dimension, cast(int) max(w, h));
        }
    }

    side_length := 1;
    while side_length < largest_dimension side_length *= 2;
    return min(max(side_length, minimum_side_length), maximum_side_length);
}

append_packed_texture_using_allocator :: (
    metadata: *Packed_Texture_Layout,
    packed_texture: Texture_Placement,
    allocator: Allocator,
) {
    push_allocator(allocator);
    persistent_texture := packed_texture;
    persistent_texture.path = copy_string(packed_texture.path);
    array_add(*metadata.textures, persistent_texture);
}

// Placements describe the image stored on the page, which can be smaller than
// the source file. Keep oversized images instead of dropping their materials.
packed_texture_dimensions_for_page :: (width:int,height:int,side_length_px:int)->int,int {
    assert(width>0 && height>0 && side_length_px>0);
    // Packing cells are powers of two, even for an explicitly non-power-of-two page.
    capacity:int=1;
    while capacity<=side_length_px/2 capacity*=2;
    largest:=max(width,height);
    if largest<=capacity return width,height;
    return max(1,width*capacity/largest),max(1,height*capacity/largest);
}

/*
computes atlas placement without creating, encoding, or writing atlas
images. The returned metadata owns its path strings and can be kept by a
renderer after the temporary packing nodes are released.
*/
build_packed_texture_metadata :: (side_length_px: int, texture_paths: [] string) -> Packed_Texture_Layout {
    metadata: Packed_Texture_Layout;
    if side_length_px<=0 return metadata;
    result_allocator := context.allocator;
    push_allocator(temp);
    auto_release_temp();

    texture_blocks: [..] *Texture_Block_To_Pack;
    for path: texture_paths {
        width, height, channels: s32;
        if !stbi_info(temp_c_string(path), *width, *height, *channels) {
            log_error("Failed to read image info: %", path);
            continue;
        }

        // think about if we can just use a temp allocator for this and then when done we're done lol
        block := New(Texture_Block_To_Pack);
        block.source_width,block.source_height=packed_texture_dimensions_for_page(width,height,side_length_px);
        // power-of-two cells keep every placement aligned as mip levels shrink.
        block.w = next_power_of_two_for_texture_packing(block.source_width);
        block.h = next_power_of_two_for_texture_packing(block.source_height);
        block.path = path;
        array_add(*texture_blocks, block);
    }

    quick_sort(texture_blocks, (a, b) => b.source_height - a.source_height);

    pages: [..] Texture_Page_Packing;
    for block: texture_blocks {
        placed := false;
        for *page: pages {
            // one page becomes one OpenGL texture-array layer. keeping exact
            // source dimensions together means every packed region on that
            // page reaches 1x1 at the same mip level.
            if page.source_texture_width != block.source_width
                || page.source_texture_height != block.source_height continue;
            fit(*page.packer, block);
            if block.packed_placement != null {
                array_add(*page.blocks, block);
                placed = true;
                break;
            }
        }

        if !placed {
            new_page: Texture_Page_Packing;
            new_page.source_texture_width = block.source_width;
            new_page.source_texture_height = block.source_height;
            new_page.packer = make_split_packer(side_length_px, side_length_px);
            fit(*new_page.packer, block);
            if block.packed_placement != null {
                array_add(*new_page.blocks, block);
                array_add(*pages, new_page);
            } else {
                log_error("Texture '%' (%x%) too large for %x% page",
                    block.path, block.source_width, block.source_height,
                    side_length_px, side_length_px);
            }
        }
    }

    metadata.side_length_px = side_length_px;
    for page, page_index: pages {
        for block: page.blocks {
            placement := block.packed_placement;
            if placement == null continue;
            append_packed_texture_using_allocator(
                *metadata,
                .{
                    top_left_x = placement.top_left_x,
                    top_left_y = placement.top_left_y,
                    w = block.source_width,
                    h = block.source_height,
                    path = block.path,
                    page_index = page_index,
                },
                result_allocator,
            );
        }
    }
    return metadata;
}

create :: (
    texture_paths: [] string,
    side_length_px: int = 0,
    compress_pages: bool = false,
    progress_callback: Packed_Texture_Creation_Progress_Proc = null,
    progress_context: *void = null,
    cancel_requested: *s64 = null,
) -> Packed_Textures {
    total_started_at := current_time_monotonic();
    result: Packed_Textures;
    if texture_paths.count == 0 || packed_texture_creation_cancelled(cancel_requested) return result;

    phase_started_at := current_time_monotonic();
    side_length := side_length_px;
    if side_length <= 0 side_length = recommended_texture_pack_side_length(texture_paths);
    phase_ms := to_float64_seconds(
        current_time_monotonic() - phase_started_at) * 1000.0;
    texture_packing_timing_log(tprint("[gltf timing] texture/choose page size: % ms (side=% px)",
        formatFloat(phase_ms, trailing_width = 3, zero_removal = .NO),
        side_length));

    phase_started_at = current_time_monotonic();
    metadata := build_packed_texture_metadata(side_length, texture_paths);
    result.texture_placements = metadata.textures;
    if packed_texture_creation_cancelled(cancel_requested) {
        deinit(*result);
        return .{};
    }
    phase_ms = to_float64_seconds(
        current_time_monotonic() - phase_started_at) * 1000.0;
    texture_packing_timing_log(tprint("[gltf timing] texture/build layout: % ms (placements=%)",
        formatFloat(phase_ms, trailing_width = 3, zero_removal = .NO),
        result.texture_placements.count));

    maximum_page_index := -1;
    max_mipmap_level: s32;
    for texture: result.texture_placements {
        maximum_page_index = max(maximum_page_index, texture.page_index);
        mipmap_level: s32;
        smaller_dimension := min(texture.w, texture.h);
        while smaller_dimension > 1 {
            smaller_dimension /= 2;
            mipmap_level += 1;
        }
        max_mipmap_level = max(max_mipmap_level, mipmap_level);
    }
    page_count := cast(s32) (maximum_page_index + 1);
    if page_count == 0 return result;
    assert(page_count > 0 && side_length > 0 && max_mipmap_level >= 0);

    result.pages.page_count_per_mip_level = page_count;
    phase_started_at = current_time_monotonic();
    array_resize(*result.pages.mips, max_mipmap_level + 1);
    mip_side_length_px := cast(s32) side_length;
    for *level: result.pages.mips {
        if packed_texture_creation_cancelled(cancel_requested) {
            deinit(*result);
            return .{};
        }
        level.page_side_length_px = mip_side_length_px;
        page_byte_count := cast(s64) mip_side_length_px
            * mip_side_length_px * RGBA8_BYTES_PER_PIXEL;
        // unused regions and levels beyond a page's last valid material mip stay zero.
        array_resize(*level.pixels, page_byte_count * page_count);
        mip_side_length_px = max(cast(s32) 1, mip_side_length_px / 2);
    }
    phase_ms = to_float64_seconds(
        current_time_monotonic() - phase_started_at) * 1000.0;
    texture_packing_timing_log(tprint("[gltf timing] texture/allocate pages: % ms (pages=%, mips=%)",
        formatFloat(phase_ms, trailing_width = 3, zero_removal = .NO),
        page_count,
        result.pages.mips.count));

    phase_started_at = current_time_monotonic();
    if !generate_all_mips(
        result.texture_placements,
        *result.pages,
        progress_callback,
        progress_context,
        cancel_requested,
    ) {
        deinit(*result);
        return .{};
    }
    phase_ms = to_float64_seconds(
        current_time_monotonic() - phase_started_at) * 1000.0;
    texture_packing_timing_log(tprint("[gltf timing] texture/decode and generate mips: % ms",
        formatFloat(phase_ms, trailing_width = 3, zero_removal = .NO)));

    if compress_pages {
        phase_started_at = current_time_monotonic();
        compressed := compress_packed_texture_pages(
            *result,
            progress_callback,
            progress_context,
            cancel_requested,
        );
        if !compressed {
            deinit(*result);
            return .{};
        }
        phase_ms = to_float64_seconds(
            current_time_monotonic() - phase_started_at) * 1000.0;
        texture_packing_timing_log(tprint("[gltf timing] texture/compress pages: % ms",
            formatFloat(phase_ms, trailing_width = 3, zero_removal = .NO)));
    }
    total_ms := to_float64_seconds(
        current_time_monotonic() - total_started_at) * 1000.0;
    texture_packing_timing_log(tprint("[gltf timing] texture/create total: % ms",
        formatFloat(total_ms, trailing_width = 3, zero_removal = .NO)));
    return result;
}

Low_Resolution_Preview_Generation :: struct {
    result: *Packed_Textures;
    source_dimensions: [] [2] s32;
    progress_callback: Packed_Texture_Creation_Progress_Proc;
    progress_context: *void;
    cancel_requested: *s64;

    next_texture_index: s64;
    completed_texture_count: s64;
    failed: s64;
}

generate_low_resolution_preview_texture :: (
    generation: *Low_Resolution_Preview_Generation,
    texture_index: int,
) -> bool {
    if packed_texture_creation_cancelled(generation.cancel_requested) return false;
    placement := generation.result.texture_placements[texture_index];

    stbi_set_flip_vertically_on_load_thread(0);
    source_width, source_height, channels: s32;
    decoded_pixels := stbi_load(
        temp_c_string(placement.path),
        *source_width,
        *source_height,
        *channels,
        RGBA8_CHANNEL_COUNT,
    );
    if decoded_pixels == null ||
       source_width != generation.source_dimensions[texture_index][0] ||
       source_height != generation.source_dimensions[texture_index][1] {
        if decoded_pixels != null stbi_image_free(decoded_pixels);
        return false;
    }

    preview_pixels: [..] u8;
    array_resize(
        *preview_pixels,
        cast(s64) placement.w * placement.h * RGBA8_BYTES_PER_PIXEL,
    );
    // First visibility values speed over reconstruction quality. Sampling one
    // representative source texel per preview texel avoids running an
    // expensive reconstruction filter across every full-resolution source.
    for preview_y: 0..placement.h - 1 {
        source_y := min(
            cast(int) source_height - 1,
            preview_y * source_height / placement.h,
        );
        for preview_x: 0..placement.w - 1 {
            source_x := min(
                cast(int) source_width - 1,
                preview_x * source_width / placement.w,
            );
            memcpy(
                preview_pixels.data
                    + (preview_y * placement.w + preview_x) * RGBA8_BYTES_PER_PIXEL,
                decoded_pixels
                    + (source_y * source_width + source_x) * RGBA8_BYTES_PER_PIXEL,
                RGBA8_BYTES_PER_PIXEL,
            );
        }
    }
    stbi_image_free(decoded_pixels);

    width := cast(s32) placement.w;
    height := cast(s32) placement.h;
    previous_pixels := preview_pixels;
    mipmap_level: s32;
    while true {
        if packed_texture_creation_cancelled(generation.cancel_requested) {
            array_free(previous_pixels);
            return false;
        }
        copy_texture_pixels_into_page(
            *generation.result.pages,
            placement,
            mipmap_level,
            previous_pixels.data,
            width,
            height,
        );
        if min(width, height) == 1 break;

        next_width := max(cast(s32) 1, width / 2);
        next_height := max(cast(s32) 1, height / 2);
        next_pixels: [..] u8;
        array_resize(
            *next_pixels,
            cast(s64) next_width * next_height * RGBA8_BYTES_PER_PIXEL,
        );
        resized := stbir_resize_uint8(
            previous_pixels.data,
            width,
            height,
            width * RGBA8_BYTES_PER_PIXEL,
            next_pixels.data,
            next_width,
            next_height,
            next_width * RGBA8_BYTES_PER_PIXEL,
            RGBA8_CHANNEL_COUNT,
        );
        if resized == 0 {
            array_free(next_pixels);
            array_free(previous_pixels);
            return false;
        }

        array_free(previous_pixels);
        previous_pixels = next_pixels;
        width = next_width;
        height = next_height;
        mipmap_level += 1;
    }
    array_free(previous_pixels);

    completed_count := atomic_add(*generation.completed_texture_count, 1) + 1;
    if generation.progress_callback != null {
        generation.progress_callback(
            .GENERATING_MIPMAPS,
            completed_count,
            generation.result.texture_placements.count,
            texture_index + 1,
            generation.result.texture_placements.count,
            mipmap_level + 1,
            generation.result.pages.mips.count,
            generation.progress_context,
        );
    }
    return true;
}

low_resolution_preview_job :: (data: *void) {
    generation := cast(*Low_Resolution_Preview_Generation) data;
    texture_count := generation.result.texture_placements.count;
    while atomic_read(*generation.failed) == 0 {
        if packed_texture_creation_cancelled(generation.cancel_requested) {
            atomic_write(*generation.failed, 1);
            return;
        }
        texture_index := atomic_add(*generation.next_texture_index, 1);
        if texture_index >= texture_count return;
        if !generate_low_resolution_preview_texture(
            generation,
            cast(int) texture_index,
        ) {
            atomic_write(*generation.failed, 1);
            return;
        }
    }
}

/*
Builds a small, uncompressed version of the same packed layout. Page and
metadata indices remain stable so renderables created for this preview can use
a full-resolution pack later without rebuilding geometry.

Every source image still has to be decoded, but it is resized directly to the
preview resolution. This avoids allocating the full RGBA page pyramid and,
most importantly, avoids BC3 compression on the path to first visibility.
*/
create_low_resolution_preview :: (
    texture_paths: [] string,
    maximum_page_side_length_px: s32 = 32,
    progress_callback: Packed_Texture_Creation_Progress_Proc = null,
    progress_context: *void = null,
    job_system: *Job_System = null,
    cancel_requested: *s64 = null,
) -> Packed_Textures {
    result: Packed_Textures;
    if texture_paths.count == 0 || maximum_page_side_length_px <= 0 ||
       packed_texture_creation_cancelled(cancel_requested) return result;

    full_page_side := recommended_texture_pack_side_length(texture_paths);
    layout := build_packed_texture_metadata(full_page_side, texture_paths);
    if layout.textures.count == 0 return result;

    maximum_page_index := -1;
    for placement: layout.textures {
        maximum_page_index = max(maximum_page_index, placement.page_index);
    }
    page_count := maximum_page_index + 1;
    if page_count <= 0 {
        deinit(*layout);
        return result;
    }

    preview_page_side: s32 = 1;
    while preview_page_side < maximum_page_side_length_px preview_page_side *= 2;
    preview_page_side = min(preview_page_side, cast(s32) full_page_side);

    source_dimensions: [..] [2] s32;
    defer array_free(source_dimensions);
    array_resize(*source_dimensions, layout.textures.count);

    page_maximum_extent: [..] s32;
    defer array_free(page_maximum_extent);
    array_resize(*page_maximum_extent, page_count);
    for placement, index: layout.textures {
        // The layout can contain a downscaled image; validate previews against
        // the actual source file rather than its fitted placement dimensions.
        width,height,channels:s32;
        if !stbi_info(temp_c_string(placement.path),*width,*height,*channels) {
            deinit(*layout);return result;
        }
        source_dimensions[index] = .[width,height];
        extent := max(
            placement.top_left_x + placement.w,
            placement.top_left_y + placement.h,
        );
        page_maximum_extent[placement.page_index] = max(
            page_maximum_extent[placement.page_index],
            cast(s32) extent,
        );
    }

    page_divisors: [..] s32;
    defer array_free(page_divisors);
    array_resize(*page_divisors, page_count);
    for *divisor, page_index: page_divisors {
        divisor.* = 1;
        while page_maximum_extent[page_index] / divisor.* > preview_page_side {
            divisor.* *= 2;
        }
    }

    for *placement: layout.textures {
        divisor := page_divisors[placement.page_index];
        placement.top_left_x /= divisor;
        placement.top_left_y /= divisor;
        placement.w = max(1, placement.w / divisor);
        placement.h = max(1, placement.h / divisor);
    }
    result.texture_placements = layout.textures;
    empty_placements: [..] Texture_Placement;
    layout.textures = empty_placements;

    result.pages.page_count_per_mip_level = cast(s32) page_count;
    mip_side := preview_page_side;
    while true {
        level: Packed_Texture_Pages_At_Mip_Level;
        level.page_side_length_px = mip_side;
        array_resize(
            *level.pixels,
            packed_texture_page_byte_count(mip_side, false) * page_count,
        );
        array_add(*result.pages.mips, level);
        if mip_side == 1 break;
        mip_side = max(cast(s32) 1, mip_side / 2);
    }

    generation: Low_Resolution_Preview_Generation;
    generation.result = *result;
    generation.source_dimensions = source_dimensions;
    generation.progress_callback = progress_callback;
    generation.progress_context = progress_context;
    generation.cancel_requested = cancel_requested;

    // This proc normally runs inside one job-system worker. Leave that parent
    // worker out of the child count so a one-worker system always falls back
    // to the sequential path instead of waiting on itself.
    child_job_count: int;
    if job_system != null {
        child_job_count = min(
            result.texture_placements.count,
            max(0, job_system.workers.count - 1),
        );
    }
    if child_job_count > 0 {
        completion_group: Job_Completion_Group;
        for 1..child_job_count {
            submit(job_system, .{
                proc = low_resolution_preview_job,
                data = *generation,
                completion_group = *completion_group,
            });
        }
        while atomic_read(*completion_group.remaining) > 0 {
            sleep_milliseconds(1);
        }
    } else {
        low_resolution_preview_job(*generation);
    }

    if atomic_read(*generation.failed) != 0 ||
       packed_texture_creation_cancelled(cancel_requested) {
        deinit(*result);
        return .{};
    }
    return result;
}

// compress the finished pages independently, preserving page and mip order.
compress_packed_texture_pages :: (
    textures: *Packed_Textures,
    progress_callback: Packed_Texture_Creation_Progress_Proc = null,
    progress_context: *void = null,
    cancel_requested: *s64 = null,
) -> bool {
    if textures.compressed return true;
    if packed_texture_creation_cancelled(cancel_requested) return false;
    assert(packed_textures_valid(textures));

    total_work: s64;
    for level: textures.pages.mips {
        blocks_per_axis := (cast(s64) level.page_side_length_px
            + BC3_BLOCK_SIDE_LENGTH_PX - 1) / BC3_BLOCK_SIDE_LENGTH_PX;
        total_work += blocks_per_axis * blocks_per_axis
            * textures.pages.page_count_per_mip_level;
    }

    completed_work: s64;
    for *level, mipmap_level: textures.pages.mips {
        if packed_texture_creation_cancelled(cancel_requested) return false;
        side := level.page_side_length_px;
        blocks_per_axis := (cast(s64) side + BC3_BLOCK_SIDE_LENGTH_PX - 1) / BC3_BLOCK_SIDE_LENGTH_PX;
        source_page_byte_count := packed_texture_page_byte_count(side, false);
        compressed_page_byte_count := packed_texture_page_byte_count(side, true);
        compressed_pixels: [..] u8;
        array_resize(*compressed_pixels, compressed_page_byte_count * textures.pages.page_count_per_mip_level);
        for page: 0..textures.pages.page_count_per_mip_level - 1 {
            if packed_texture_creation_cancelled(cancel_requested) {
                array_free(compressed_pixels);
                return false;
            }
            if progress_callback != null {
                progress_callback(
                    .COMPRESSING,
                    completed_work,
                    total_work,
                    page + 1,
                    textures.pages.page_count_per_mip_level,
                    mipmap_level + 1,
                    textures.pages.mips.count,
                    progress_context,
                );
            }
            source := level.pixels.data + page * source_page_byte_count;
            destination := compressed_pixels.data + page * compressed_page_byte_count;
            for block_y: 0..blocks_per_axis - 1 {
                if packed_texture_creation_cancelled(cancel_requested) {
                    array_free(compressed_pixels);
                    return false;
                }
                for block_x: 0..blocks_per_axis - 1 {
                    block: [BC3_BLOCK_SIDE_LENGTH_PX * BC3_BLOCK_SIDE_LENGTH_PX * RGBA8_BYTES_PER_PIXEL] u8 = ---;
                    for y: 0..BC3_BLOCK_SIDE_LENGTH_PX - 1 {
                        for x: 0..BC3_BLOCK_SIDE_LENGTH_PX - 1 {
                            // repeat edge pixels for partial blocks and the 2x2/1x1 mips.
                            source_x := min(block_x * BC3_BLOCK_SIDE_LENGTH_PX + x, side - 1);
                            source_y := min(block_y * BC3_BLOCK_SIDE_LENGTH_PX + y, side - 1);
                            memcpy(block.data + (y * BC3_BLOCK_SIDE_LENGTH_PX + x) * RGBA8_BYTES_PER_PIXEL,
                                source + (source_y * side + source_x) * RGBA8_BYTES_PER_PIXEL,
                                RGBA8_BYTES_PER_PIXEL);
                        }
                    }
                    compress_bc3_block(
                        destination + (block_y * blocks_per_axis + block_x) * BC3_BYTES_PER_BLOCK,
                        block.data);
                }
                completed_work += blocks_per_axis;
                if progress_callback != null {
                    progress_callback(
                        .COMPRESSING,
                        completed_work,
                        total_work,
                        page + 1,
                        textures.pages.page_count_per_mip_level,
                        mipmap_level + 1,
                        textures.pages.mips.count,
                        progress_context,
                    );
                }
            }
        }
        array_free(level.pixels);
        level.pixels = compressed_pixels;
    }
    textures.compressed = true;
    return true;
}

pack_texture_paths :: (
    side_length_px: int,
    force: bool,
    texture_paths: [..] string,
    progress_callback: Texture_Packing_Progress_Proc = null,
    progress_context: *void = null,
    max_texture_side_px := 0,
) {
    stbi_set_flip_vertically_on_load(0);
    defer stbi_set_flip_vertically_on_load(0);

    /*
    the following lines let me do new anywhere and not have to care about memory because
    after this function is done all required data is stored to file.
    */
    push_allocator(temp); // everything occurs on temporary storage
    auto_release_temp(); // when done temporary storage is reset, this is probably unnessary as someone's going to reset temp storage at some point.

    slog_scoped("pack_textures");

    if !force && !should_repack(
        texture_paths,
        side_length_px,
        progress_callback,
        progress_context,
        max_texture_side_px,
    ) {
        slog("All textures up to date, skipping repack.");
        return;
    }

    slog("Found % texture paths", texture_paths.count);
    for texture_paths  log("  %", it);

    texture_blocks: [..] *Texture_Block_To_Pack;

    for texture_paths {
        texture_packing_report_progress(progress_callback, progress_context);
        w, h, channels: s32;
        ok := stbi_info(temp_c_string(it), *w, *h, *channels);
        if !ok {
            log_error("Failed to read image info: %", it);
            continue;
        }

        block := New(Texture_Block_To_Pack);
        block.source_width = cast(int) w;
        block.source_height = cast(int) h;
        if max_texture_side_px > 0
            && (block.source_width > max_texture_side_px
                || block.source_height > max_texture_side_px) {
            if block.source_width >= block.source_height {
                block.source_height = max(
                    1,
                    block.source_height * max_texture_side_px / block.source_width,
                );
                block.source_width = max_texture_side_px;
            } else {
                block.source_width = max(
                    1,
                    block.source_width * max_texture_side_px / block.source_height,
                );
                block.source_height = max_texture_side_px;
            }
        }
        block.w = next_power_of_two_for_texture_packing(block.source_width);
        block.h = next_power_of_two_for_texture_packing(block.source_height);
        block.path = it;
        array_add(*texture_blocks, block);
    }

    quick_sort(texture_blocks, (a, b) => b.source_height - a.source_height);

    pages: [..] Texture_Page_Packing;

    for texture_blocks {
        texture_packing_report_progress(progress_callback, progress_context);
        block := it;
        placed := false;

        for * page: pages {
            if page.source_texture_width != block.source_width
                || page.source_texture_height != block.source_height continue;
            fit(*page.packer, block);
            if block.packed_placement != null {
                array_add(*page.blocks, block);
                placed = true;
                break;
            }
        }

        if !placed {
            new_page: Texture_Page_Packing;
            new_page.source_texture_width = block.source_width;
            new_page.source_texture_height = block.source_height;
            new_page.packer = make_split_packer(side_length_px, side_length_px);

            fit(*new_page.packer, block);
            if block.packed_placement != null {
                array_add(*new_page.blocks, block);
            } else {
                log_error("Texture '%' (%x%) too large for %x% page",
                    block.path, block.source_width, block.source_height,
                    side_length_px, side_length_px);
            }

            array_add(*pages, new_page);
        }
    }

    make_directory_if_it_does_not_exist("data/packed_textures");

    all_packed: [..] Texture_Placement;

    for page, page_index: pages {
        texture_packing_report_progress(progress_callback, progress_context);
        atlas_byte_count := side_length_px
            * side_length_px
            * RGBA8_BYTES_PER_PIXEL;
        image_data := cast(*u8) alloc(atlas_byte_count);
        memset(image_data, 0, cast(s64) atlas_byte_count);

        for block: page.blocks {
            texture_packing_report_progress(progress_callback, progress_context);
            placement := block.packed_placement;
            if placement == null continue;

            img_w, img_h, img_channels: s32;
            pixels := stbi_load(
                temp_c_string(block.path),
                *img_w,
                *img_h,
                *img_channels,
                RGBA8_CHANNEL_COUNT);
            if pixels == null {
                log_error("Failed to load image: %", block.path);
                continue;
            }
            defer stbi_image_free(pixels);  // stbi uses C malloc, still needed (doesn't care about jai context)

            packed_pixels := pixels;
            resized_pixels: *u8;
            if cast(int) img_w != block.source_width
                || cast(int) img_h != block.source_height {
                resized_pixels = cast(*u8) alloc(
                    block.source_width
                    * block.source_height
                    * RGBA8_BYTES_PER_PIXEL,
                );
                resize_ok := stbir_resize_uint8(
                    pixels,
                    img_w,
                    img_h,
                    0,
                    resized_pixels,
                    cast(s32) block.source_width,
                    cast(s32) block.source_height,
                    0,
                    RGBA8_CHANNEL_COUNT,
                );
                if resize_ok == 0 {
                    log_error("Failed to resize image for runtime atlas: %", block.path);
                    free(resized_pixels);
                    continue;
                }
                packed_pixels = resized_pixels;
            }

            for row: 0..block.source_height - 1 {
                src := packed_pixels
                    + row * block.source_width * RGBA8_BYTES_PER_PIXEL;
                dst_x := placement.top_left_x;
                dst_y := placement.top_left_y + row;
                dst := image_data
                    + (dst_y * side_length_px + dst_x)
                    * RGBA8_BYTES_PER_PIXEL;
                memcpy(
                    dst,
                    src,
                    cast(s64) (block.source_width * RGBA8_BYTES_PER_PIXEL));
            }
            if resized_pixels != null free(resized_pixels);

            array_add(*all_packed, Texture_Placement.{
                top_left_x = placement.top_left_x,
                top_left_y = placement.top_left_y,
                w = block.source_width,
                h = block.source_height,
                path = block.path,
                page_index = page_index,
            });
        }

        filename := tprint("data/packed_textures/packed_texture_%.png", page_index);
        stbi_write_png(
            temp_c_string(filename),
            xx side_length_px,
            xx side_length_px,
            RGBA8_CHANNEL_COUNT,
            image_data,
            xx (side_length_px * RGBA8_BYTES_PER_PIXEL)
        );
        log("Wrote atlas: % (% textures)", filename, page.blocks.count);
        texture_packing_report_progress(progress_callback, progress_context);
    }

    //  serialize metadata and write to file

    metadata: Packed_Texture_Layout;
    metadata.textures = all_packed;
    metadata.side_length_px = side_length_px;

    metadata_string, ok := struct_to_string_pretty(metadata);
    if ok {
        write_entire_file("data/packed_textures/packed_textures.metadata", metadata_string);
        log("Wrote metadata: data/packed_textures/packed_textures.metadata (% entries)", all_packed.count);
    } else {
        log_error("Failed to serialize packed texture metadata");
    }

    save_pack_manifest(
        texture_paths,
        side_length_px,
        progress_callback,
        progress_context,
        max_texture_side_px,
    );
}

pack_textures :: (side_length_px: int = 256, force: bool = false, texture_directory: string) {
    texture_paths := get_texture_paths(texture_directory);
    pack_texture_paths(side_length_px, force, texture_paths);
}

pack_textures :: (side_length_px: int = 256, force: bool = false, texture_directories: [] string) {
    texture_paths := get_texture_paths(texture_directories);
    pack_texture_paths(side_length_px, force, texture_paths);
}



// generate one texture's mips at a time and copy each directly into the finished pages.
generate_all_mips :: (
    texture_placements: [] Texture_Placement,
    pages: *Packed_Texture_Pages,
    progress_callback: Packed_Texture_Creation_Progress_Proc,
    progress_context: *void,
    cancel_requested: *s64 = null,
) -> bool {
    stbi_set_flip_vertically_on_load_thread(0);

    total_work: s64;
    for texture: texture_placements {
        width := texture.w;
        height := texture.h;
        while true {
            total_work += cast(s64) width * cast(s64) height;
            if min(width, height) == 1 break;
            width = max(1, width / 2);
            height = max(1, height / 2);
        }
    }

    completed_work: s64;
    for texture, texture_index: texture_placements {
        if packed_texture_creation_cancelled(cancel_requested) return false;
        texture_started_at := current_time_monotonic();
        mipmap_count := 1;
        mip_width := texture.w;
        mip_height := texture.h;
        while min(mip_width, mip_height) > 1 {
            mip_width = max(1, mip_width / 2);
            mip_height = max(1, mip_height / 2);
            mipmap_count += 1;
        }
        if progress_callback != null {
            progress_callback(
                .GENERATING_MIPMAPS,
                completed_work,
                total_work,
                texture_index + 1,
                texture_placements.count,
                0,
                mipmap_count,
                progress_context,
            );
        }
        channels: s32;
        width, height: s32;
        decoded_pixels := stbi_load(
            temp_c_string(texture.path), *width, *height, *channels, RGBA8_CHANNEL_COUNT);
        if decoded_pixels == null {
            log_error("Failed to decode packed texture source: %", texture.path);
            return false;
        }
        defer stbi_image_free(decoded_pixels);
        fitted_width,fitted_height:=packed_texture_dimensions_for_page(width,height,pages.mips[0].page_side_length_px);
        if fitted_width != texture.w || fitted_height != texture.h {
            log_error("Packed texture source dimensions changed for %: metadata=%x%, decoded=%x%",
                texture.path, texture.w, texture.h, width, height);
            return false;
        }
        source_width := width;
        source_height := height;

        fitted_pixels:[..]u8;defer array_free(fitted_pixels);
        previous_pixels := decoded_pixels;
        if width!=texture.w || height!=texture.h {
            if packed_texture_creation_cancelled(cancel_requested) return false;
            array_resize(*fitted_pixels,texture.w*texture.h*RGBA8_BYTES_PER_PIXEL);
            if stbir_resize_uint8(decoded_pixels,width,height,width*RGBA8_BYTES_PER_PIXEL,
                fitted_pixels.data,cast(s32)texture.w,cast(s32)texture.h,cast(s32)texture.w*RGBA8_BYTES_PER_PIXEL,
                RGBA8_CHANNEL_COUNT)==0 {
                log_error("Failed to fit oversized packed texture source: %",texture.path);return false;
            }
            width=cast(s32)texture.w;height=cast(s32)texture.h;
            previous_pixels=fitted_pixels.data;
        }
        mip_pixels: [..] u8;
        defer array_free(mip_pixels);
        mipmap_level: s32;
        while true {
            if packed_texture_creation_cancelled(cancel_requested) return false;
            if progress_callback != null {
                progress_callback(
                    .GENERATING_MIPMAPS,
                    completed_work,
                    total_work,
                    texture_index + 1,
                    texture_placements.count,
                    mipmap_level + 1,
                    mipmap_count,
                    progress_context,
                );
            }
            mip_work := cast(s64) width * cast(s64) height;
            copy_texture_pixels_into_page(pages, texture, mipmap_level, previous_pixels, width, height);
            // the shader clamps this material to its final valid mip, even if
            // larger materials require more levels in the shared texture array.
            if min(width, height) == 1 {
                completed_work += mip_work;
                if progress_callback != null {
                    progress_callback(
                        .GENERATING_MIPMAPS,
                        completed_work,
                        total_work,
                        texture_index + 1,
                        texture_placements.count,
                        mipmap_level + 1,
                        mipmap_count,
                        progress_context,
                    );
                }
                break;
            }

            next_width := max(cast(s32) 1, width / 2);
            next_height := max(cast(s32) 1, height / 2);
            next_pixels: [..] u8;
            array_resize(*next_pixels, cast(s64) next_width * next_height * RGBA8_BYTES_PER_PIXEL);
            // resize the individual texture, so neighbors on its page cannot bleed into it.
            resized := stbir_resize_uint8(
                previous_pixels, width, height, width * RGBA8_BYTES_PER_PIXEL,
                next_pixels.data, next_width, next_height, next_width * RGBA8_BYTES_PER_PIXEL,
                RGBA8_CHANNEL_COUNT);
            if resized == 0 {
                array_free(next_pixels);
                log_error("Failed to generate mip % for '%'", mipmap_level + 1, texture.path);
                return false;
            }
            array_free(mip_pixels);
            mip_pixels = next_pixels;
            previous_pixels = mip_pixels.data;
            width = next_width;
            height = next_height;
            completed_work += mip_work;
            if progress_callback != null {
                progress_callback(
                    .GENERATING_MIPMAPS,
                    completed_work,
                    total_work,
                    texture_index + 1,
                    texture_placements.count,
                    mipmap_level + 1,
                    mipmap_count,
                    progress_context,
                );
            }
            mipmap_level += 1;
        }
        texture_ms := to_float64_seconds(
            current_time_monotonic() - texture_started_at) * 1000.0;
        texture_packing_timing_log(tprint("[gltf timing] texture/mips '%': % ms (%x%, levels=%)",
            texture.path,
            formatFloat(texture_ms, trailing_width = 3, zero_removal = .NO),
            source_width,
            source_height,
            mipmap_level + 1));
    }
    return true;
}
