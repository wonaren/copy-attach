use crate::image::{create_thumbnail_fast, decode_png, encode_png, encode_png_into, image_hash};
use crate::types::ClipboardEntry;
use super::{make_image, make_test_image_rgba, make_text};

#[test]
fn test_encode_png_into_reuses_buffer() {
    let rgba = make_test_image_rgba(16, 16, 100);
    let expected = encode_png(16, 16, &rgba).expect("encode should succeed");

    let mut reused = Vec::with_capacity(64 * 1024);
    reused.extend_from_slice(&[0xAB; 4096]);
    assert!(encode_png_into(16, 16, &rgba, &mut reused).is_some());
    assert_eq!(reused, expected, "encode_png_into must clear stale bytes");

    let cap = reused.capacity();
    assert!(encode_png_into(16, 16, &rgba, &mut reused).is_some());
    assert_eq!(reused.capacity(), cap, "scratch buffer must be reused, not reallocated");
    assert_eq!(reused, expected);
}

#[test]
fn test_encode_png_into_reserves_room_for_png_overhead() {
    let mut seed: u32 = 0x1234_5678;
    let mut next = || {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        (seed >> 24) as u8
    };
    for &(w, h) in &[(37u32, 23u32), (300, 180), (1920, 1080), (600, 3000)] {
        let rgba: Vec<u8> = (0..(w as usize * h as usize * 4)).map(|_| next()).collect();
        let png = encode_png(w, h, &rgba).expect("encode should succeed");
        assert!(png.len() > rgba.len(), "incompressible RGBA expands once PNG framing is added");
        let needed = crate::image::png_encode_capacity(h, rgba.len()).expect("capacity bound");
        assert!(png.len() <= needed, "PNG output must fit the reserved bound for {w}x{h}");
        assert_eq!(png.capacity(), needed, "encode_png must allocate once with the bound for {w}x{h}");

        let mut out = Vec::with_capacity(needed);
        let ptr = out.as_ptr();
        assert!(encode_png_into(w, h, &rgba, &mut out).is_some());
        assert_eq!(out.as_ptr(), ptr, "encoding into a sized buffer must not reallocate for {w}x{h}");
        assert_eq!(out.capacity(), needed);
        assert_eq!(out, png);
    }
}

#[test]
fn test_encode_decode_png() {
    let rgba = make_test_image_rgba(16, 16, 100);
    let png = encode_png(16, 16, &rgba).expect("encode should succeed");
    assert!(!png.is_empty());
    let (decoded, w, h) = decode_png(&png).expect("decode should succeed");
    assert_eq!(w, 16);
    assert_eq!(h, 16);
    assert_eq!(decoded.len(), 16 * 16 * 4);
}

#[test]
fn test_decode_png_rgba8_into_pooled_buffer() {
    let rgba = make_test_image_rgba(4, 3, 7);
    let png = encode_png(4, 3, &rgba).expect("encode should succeed");

    let mut pooled = Vec::with_capacity(1024);
    pooled.extend_from_slice(&[0xEE; 64]);
    let (w, h) = crate::image::decode_png_rgba8_into(&png, &mut pooled)
        .expect("RGBA8 PNG must decode into the pooled buffer");
    assert_eq!((w, h), (4, 3));
    assert_eq!(pooled.len(), 4 * 3 * 4, "buffer must be exactly the image size");
    assert_eq!(&pooled[..], &rgba[..], "pooled decode must match generic decode bytes");
    assert!(pooled.capacity() >= 1024, "pre-grown scratch capacity must be retained");
}

#[test]
fn test_decode_png_rgba8_into_rejects_other_formats() {
    let rgb = image::ImageBuffer::<image::Rgb<u8>, Vec<u8>>::from_pixel(2, 2, image::Rgb([1, 2, 3]));
    let mut bytes = Vec::new();
    rgb.write_to(&mut std::io::Cursor::new(&mut bytes), image::ImageFormat::Png).unwrap();

    let gray = image::ImageBuffer::<image::Luma<u8>, Vec<u8>>::from_pixel(2, 2, image::Luma([9]));
    let mut gray_bytes = Vec::new();
    gray.write_to(&mut std::io::Cursor::new(&mut gray_bytes), image::ImageFormat::Png).unwrap();

    for png in [&bytes, &gray_bytes] {
        let mut buf = Vec::new();
        assert!(
            crate::image::decode_png_rgba8_into(png, &mut buf).is_none(),
            "non-RGBA8 PNG must fall back to the generic decoder"
        );
    }
}

#[test]
fn test_create_thumbnail_fits_display_box() {
    let rgba = make_test_image_rgba(4000, 100, 150);
    let (_, tw, th) = create_thumbnail_fast(4000, 100, &rgba).expect("flat thumbnail");
    assert_eq!(tw, crate::image::THUMB_BOX_W, "a 40:1 source is width-bounded");
    assert!(th <= crate::image::THUMB_BOX_H);

    let rgba = make_test_image_rgba(1920, 1080, 150);
    let (_, tw, th) = create_thumbnail_fast(1920, 1080, &rgba).expect("screenshot thumbnail");
    assert!(tw <= crate::image::THUMB_BOX_W);
    assert_eq!(th, crate::image::THUMB_BOX_H, "a 16:9 source is height-bounded");

    let rgba = make_test_image_rgba(1362, 1774, 150);
    let (_, tw, th) = create_thumbnail_fast(1362, 1774, &rgba).expect("portrait thumbnail");
    assert_eq!(th, crate::image::THUMB_BOX_H, "a portrait source is height-bounded");
    assert!(tw <= crate::image::THUMB_BOX_W);

    let rgba = make_test_image_rgba(200, 100, 150);
    let (_, tw, th) = create_thumbnail_fast(200, 100, &rgba).expect("identity thumbnail");
    assert_eq!((tw, th), (200, 100), "in-box sources must not be resized");
}

#[test]
fn test_image_hash_consistency() {
    let data1 = make_test_image_rgba(10, 10, 200);
    let data2 = make_test_image_rgba(10, 10, 200);
    assert_eq!(image_hash(&data1, 10, 10), image_hash(&data2, 10, 10));
}

#[test]
fn test_image_hash_different() {
    let data1 = make_test_image_rgba(10, 10, 200);
    let data2 = make_test_image_rgba(10, 10, 100);
    assert_ne!(image_hash(&data1, 10, 10), image_hash(&data2, 10, 10));
}

#[test]
fn test_source_app_fields() {
    let mut t = make_text("hello", 1);
    let img_data = make_test_image_rgba(5, 5, 50);
    let mut i = make_image(&img_data, 5, 5, 2);
    if let ClipboardEntry::Text { ref mut source_name, ref mut source_bundle_id, .. } = t {
        *source_name = "Safari".into();
        *source_bundle_id = "com.apple.Safari".into();
    }
    if let ClipboardEntry::Image { ref mut source_name, ref mut source_bundle_id, .. } = i {
        *source_name = "Photos".into();
        *source_bundle_id = "com.apple.Photos".into();
    }
    assert_eq!(t.source_name(), "Safari");
    assert_eq!(t.source_bundle_id(), "com.apple.Safari");
    assert_eq!(i.source_name(), "Photos");
    assert_eq!(i.source_bundle_id(), "com.apple.Photos");
}

#[test]
fn test_item_types() {
    let t = make_text("test", 1);
    let img_data = make_test_image_rgba(5, 5, 50);
    let i = make_image(&img_data, 5, 5, 2);
    assert_eq!(t.content_type(), 0);
    assert_eq!(i.content_type(), 1);
}

#[test]
fn test_item_timestamps() {
    let t = make_text("a", 1000);
    let img_data = make_test_image_rgba(5, 5, 50);
    let i = make_image(&img_data, 5, 5, 2000);
    assert_eq!(t.timestamp(), 1000);
    assert_eq!(i.timestamp(), 2000);
}

#[test]
fn test_label_text() {
    let t = make_text("Hello World", 100);
    assert_eq!(t.label(), "Hello World");
}

#[test]
fn test_label_image() {
    let img_data = make_test_image_rgba(1920, 1080, 128);
    let i = make_image(&img_data, 1920, 1080, 100);
    assert_eq!(i.label(), "Image (1920×1080)");
}

#[test]
fn test_label_multibyte() {
    let cn = "这是一个测试中文文本用于验证标签截断功能是否正常工作";
    let t = make_text(cn, 100);
    let label = t.label();
    assert!(label.chars().count() <= 61);
    assert!(label.contains("这是一个"));
}

#[test]
fn test_preview_text() {
    let short = make_text("short", 100);
    assert_eq!(short.preview(), "short");

    let long: String = (0..300).map(|_| '汉').collect();
    let t = make_text(&long, 100);
    assert_eq!(t.preview().chars().count(), 256);
    assert!(t.preview().starts_with('汉'));

    let emoji = make_text(&"😀".repeat(300), 100);
    assert_eq!(emoji.preview().chars().count(), 256);
}

#[test]
fn test_preview_text_elides_with_real_tail() {
    let text = format!("{}START{}", "中".repeat(500), "-THE-REAL-END");
    let t = make_text(&text, 100);
    let p = t.preview();
    assert_eq!(p.chars().count(), 256);
    assert!(p.starts_with('中'));
    assert!(p.ends_with("-THE-REAL-END"));
    assert_eq!(p.matches("……").count(), 1);

    let fits = "a".repeat(256);
    assert_eq!(make_text(&fits, 100).preview(), fits);
    let just_over = "a".repeat(257);
    assert_ne!(make_text(&just_over, 100).preview(), just_over);
}

#[test]
fn test_preview_image() {
    let img_data = make_test_image_rgba(1920, 1080, 128);
    let i = make_image(&img_data, 1920, 1080, 100);
    assert!(i.preview().is_empty());
}

#[test]
fn test_image_hash_is_stable_fnv1a() {
    assert_eq!(image_hash(&[0, 1, 2, 3], 2, 3), 0xeaa1_0eff_b6c1_2ad4);
}

#[test]
fn test_resize_rgba_downscales() {
    let src = make_test_image_rgba(4, 4, 42);
    let out = crate::image::resize_rgba(&src, 4, 4, 2, 2).expect("resize should succeed");
    assert_eq!(out.len(), 2 * 2 * 4);
    let solid = [0x80u8, 0x40, 0x20, 0xFF];
    let src4 = solid.repeat(16);
    let out4 = crate::image::resize_rgba(&src4, 4, 4, 2, 2).expect("resize should succeed");
    for px in out4.as_chunks::<4>().0 {
        assert_eq!(px, &solid[..], "constant input must stay constant");
    }
}

#[test]
fn test_resize_rgba_no_upscale() {
    let src = make_test_image_rgba(4, 3, 7);
    let same = crate::image::resize_rgba(&src, 4, 3, 4, 3).expect("resize should succeed");
    assert_eq!(same, src, "same-size output must be a byte copy");

    let bigger = crate::image::resize_rgba(&src, 4, 3, 8, 6).expect("resize should succeed");
    assert_eq!(bigger, src, "upscale request must return the source unchanged");
}

#[test]
fn test_resize_rgba_edges_and_invalid() {
    let tiny = vec![0xFFu8; 4];
    let out = crate::image::resize_rgba(&tiny, 1, 1, 1, 1).expect("1×1 resize should succeed");
    assert_eq!(out, tiny);
    let out2 = crate::image::resize_rgba(&tiny, 2, 2, 1, 1);
    assert!(out2.is_none(), "short source must be rejected, not read out of bounds");

    assert!(crate::image::resize_rgba(&tiny, 0, 1, 1, 1).is_none());
    assert!(crate::image::resize_rgba(&tiny, 1, 0, 1, 1).is_none());
    assert!(crate::image::resize_rgba(&tiny, 1, 1, 0, 1).is_none());
    assert!(crate::image::resize_rgba(&tiny, 1, 1, 1, 0).is_none());
    assert!(crate::image::resize_rgba(&[], 1, 1, 1, 1).is_none());
}

#[test]
fn test_resize_rgba_vertical_quality() {
    let w = 2u32;
    let h = 8u32;
    let mut src = Vec::with_capacity((w * h * 4) as usize);
    for y in 0..h {
        for _ in 0..w {
            src.extend_from_slice(&[0u8, 0, 0, 255]);
            src[((y * w) as usize) * 4] = (y * 32) as u8;
        }
    }
    let out = crate::image::resize_rgba(&src, w, h, 2, 2).expect("resize should succeed");
    let top = out[0];
    let bottom = out[4 * 2];
    assert!(bottom > top, "downscaled gradient must keep dark→bright order");
    assert_eq!(out[3], 255, "alpha must survive the vertical pass");
}

#[test]
fn test_resize_rgba_into_matches_reference() {
    let mut seed: u32 = 0x12345678;
    let mut next = || {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        (seed >> 24) as u8
    };
    let cases: &[(u32, u32, u32, u32)] = &[
        (37, 23, 13, 9),
        (40, 37, 13, 11),
        (64, 48, 7, 5),
        (19, 31, 11, 19),
        (100, 90, 33, 30),
        (5, 3, 2, 1),
    ];
    for &(w, h, dw, dh) in cases {
        let src: Vec<u8> = (0..(w as usize * h as usize * 4)).map(|_| next()).collect();
        let expected = crate::image::resize_rgba_reference(&src, w, h, dw, dh).unwrap();
        let mut actual = vec![0u8; (dw as usize) * (dh as usize) * 4];
        crate::image::resize_rgba_into(&src, w, h, dw, dh, &mut actual).unwrap();
        assert_eq!(actual, expected, "resize mismatch for {w}x{h} -> {dw}x{dh}");
    }
}

#[test]
fn test_streaming_hash_and_thumbnail_match_full_decode() {
    let mut seed: u32 = 0x1234_5678;
    let mut next = || {
        seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
        (seed >> 24) as u8
    };
    let cases: &[(u32, u32)] = &[
        (37, 23),
        (300, 180),
        (400, 300),
        (1024, 768),
        (1200, 800),
        (1919, 201),
        (1920, 1080),
        (600, 3000),
    ];
    for &(w, h) in cases {
        let rgba: Vec<u8> = (0..(w as usize * h as usize * 4)).map(|_| next()).collect();
        let png = crate::image::encode_png(w, h, &rgba)
            .unwrap_or_else(|| panic!("encode_png returned None for {w}x{h}"));
        let streamed = crate::image::hash_and_thumbnail_streaming(&png)
            .unwrap_or_else(|| panic!("streaming failed for {w}x{h}"));
        assert_eq!(streamed.width, w);
        assert_eq!(streamed.height, h);
        assert_eq!(streamed.hash, crate::image::image_hash(&rgba, w, h), "hash mismatch for {w}x{h}");
        let (thumb_ref, tw, th) = crate::image::create_thumbnail_fast(w, h, &rgba)
            .unwrap_or_else(|| panic!("create_thumbnail_fast returned None for {w}x{h}"));
        assert_eq!((streamed.thumb_w, streamed.thumb_h), (tw, th), "thumb dims for {w}x{h}");
        assert_eq!(streamed.thumb_png, thumb_ref, "thumb bytes for {w}x{h}");
    }
}

#[test]
fn test_streaming_matches_full_decode_for_other_8bit_pngs() {
    fn encode<P>(img: image::ImageBuffer<P, Vec<u8>>) -> Vec<u8>
    where
        P: image::Pixel<Subpixel = u8> + image::PixelWithColorType + 'static,
    {
        let mut bytes = Vec::new();
        img.write_to(&mut std::io::Cursor::new(&mut bytes), image::ImageFormat::Png)
            .expect("encode png");
        bytes
    }

    let rgb = image::ImageBuffer::<image::Rgb<u8>, Vec<u8>>::from_fn(37, 23, |x, y| {
        image::Rgb([(x.wrapping_mul(7)) as u8, (y.wrapping_mul(11)) as u8, 200])
    });
    let gray = image::ImageBuffer::<image::Luma<u8>, Vec<u8>>::from_fn(31, 19, |x, y| {
        image::Luma([(x.wrapping_add(y).wrapping_mul(13)) as u8])
    });
    let gray_alpha = image::ImageBuffer::<image::LumaA<u8>, Vec<u8>>::from_fn(29, 17, |x, y| {
        image::LumaA([(x.wrapping_mul(5)) as u8, (y.wrapping_mul(9)) as u8])
    });

    for png in [encode(rgb), encode(gray), encode(gray_alpha)] {
        let (rgba, w, h) = crate::image::decode_png(&png).expect("full decode");
        let streamed = crate::image::hash_and_thumbnail_streaming(&png)
            .expect("8-bit PNG must stream");
        assert_eq!((streamed.width, streamed.height), (w, h));
        assert_eq!(streamed.hash, crate::image::image_hash(&rgba, w, h));
        let (thumb, tw, th) = crate::image::create_thumbnail_fast(w, h, &rgba).unwrap();
        assert_eq!((streamed.thumb_w, streamed.thumb_h), (tw, th));
        assert_eq!(streamed.thumb_png, thumb);
    }
}

#[test]
fn test_streaming_still_falls_back_for_sixteen_bit_png() {
    let img = image::ImageBuffer::<image::LumaA<u16>, Vec<u16>>::from_fn(8, 8, |x, y| {
        image::LumaA([(x.wrapping_mul(9000)) as u16, (y.wrapping_mul(7000)) as u16])
    });
    let mut bytes = Vec::new();
    image::DynamicImage::ImageLumaA16(img)
        .write_to(&mut std::io::Cursor::new(&mut bytes), image::ImageFormat::Png)
        .expect("encode 16-bit png");
    assert!(
        crate::image::hash_and_thumbnail_streaming(&bytes).is_none(),
        "16-bit PNG must stay on the full-decode fallback"
    );
}

fn to_bgra_premultiplied(rgba: &[u8]) -> Vec<u8> {
    rgba.as_chunks::<4>()
        .0
        .iter()
        .flat_map(|p| {
            let a = p[3] as u32;
            let pm = |v: u8| ((v as u32 * a + 127) / 255) as u8;
            [pm(p[2]), pm(p[1]), pm(p[0]), p[3]]
        })
        .collect()
}

#[test]
fn test_stream_resize_preview_matches_full_decode() {
    let (w, h) = (97u32, 61u32);
    let rgba = image::ImageBuffer::<image::Rgba<u8>, Vec<u8>>::from_fn(w, h, |x, y| {
        image::Rgba([
            (x.wrapping_mul(7).wrapping_add(y.wrapping_mul(3))) as u8,
            (x.wrapping_mul(x).wrapping_add(y)) as u8,
            (x ^ y.wrapping_mul(5)) as u8,
            ((x.wrapping_add(y)).wrapping_mul(3)) as u8,
        ])
    });
    let png = encode_png(w, h, &rgba.into_raw()).expect("encode should succeed");
    assert_eq!(crate::image::stream_png_dims(&png), Some((w, h)));

    for max_dim in [8u32, 16, 40, 61, 97, 200] {
        let (dw, dh) = crate::image::resize_dims(w, h, max_dim);
        let stride = (dw as usize) * 4;
        let mut streamed = vec![0u8; stride * (dh as usize)];
        crate::image::stream_resize_preview_into(&png, dw, dh, &mut streamed, stride)
            .expect("streaming resize should succeed");

        let (decoded, _, _) = decode_png(&png).expect("full decode should succeed");
        let mut expected = vec![0u8; stride * (dh as usize)];
        crate::image::resize_rgba_into(&decoded, w, h, dw, dh, &mut expected)
            .expect("full resize should succeed");

        assert_eq!(
            streamed,
            to_bgra_premultiplied(&expected),
            "streaming preview must match decode+resize converted to premultiplied BGRA (max_dim={max_dim})"
        );
    }
}

#[test]
fn test_stream_resize_preview_honors_stride() {
    let (w, h) = (40u32, 30u32);
    let rgba = image::ImageBuffer::<image::Rgba<u8>, Vec<u8>>::from_fn(w, h, |x, y| {
        image::Rgba([x as u8, y as u8, 200, 255])
    });
    let png = encode_png(w, h, &rgba.into_raw()).expect("encode should succeed");

    let (dw, dh) = (20u32, 15u32);
    let row = (dw as usize) * 4;
    let stride = row + 64;
    let mut dst = vec![0xEEu8; stride * (dh as usize)];
    crate::image::stream_resize_preview_into(&png, dw, dh, &mut dst, stride)
        .expect("streaming resize should succeed");

    let mut packed = vec![0u8; row * (dh as usize)];
    crate::image::stream_resize_preview_into(&png, dw, dh, &mut packed, row)
        .expect("packed streaming resize should succeed");

    for y in 0..dh as usize {
        assert_eq!(&dst[y * stride..y * stride + row], &packed[y * row..(y + 1) * row]);
        assert!(
            dst[y * stride + row..(y + 1) * stride].iter().all(|b| *b == 0xEE),
            "padding bytes must be untouched"
        );
    }
}

#[test]
fn test_stream_resize_preview_rejects_unsupported_png() {
    let img = image::ImageBuffer::<image::LumaA<u16>, Vec<u16>>::from_fn(8, 8, |x, y| {
        image::LumaA([(x.wrapping_mul(9000)) as u16, (y.wrapping_mul(7000)) as u16])
    });
    let mut bytes = Vec::new();
    image::DynamicImage::ImageLumaA16(img)
        .write_to(&mut std::io::Cursor::new(&mut bytes), image::ImageFormat::Png)
        .expect("encode 16-bit png");
    assert_eq!(crate::image::stream_png_dims(&bytes), None);
    let mut dst = vec![0u8; 8 * 8 * 4];
    assert!(crate::image::stream_resize_preview_into(&bytes, 4, 4, &mut dst, 16).is_none());
}

