//! 脏矩形收敛与 BGRA 暂存拷贝（纯逻辑，可单测）。

use crate::config::Rect;

pub const MAX_RECTS: usize = 16;

#[inline]
fn intersects(a: Rect, b: Rect) -> bool {
    a.x < b.x + b.w && b.x < a.x + a.w && a.y < b.y + b.h && b.y < a.y + a.h
}

#[inline]
fn union(a: Rect, b: Rect) -> Rect {
    let x = a.x.min(b.x);
    let y = a.y.min(b.y);
    let right = (a.x + a.w).max(b.x + b.w);
    let bottom = (a.y + a.h).max(b.y + b.h);
    Rect {
        x,
        y,
        w: right - x,
        h: bottom - y,
    }
}

/// 把 `add` 并入 `rects`：
/// - 与任一已存矩形相交 → 回退为二者外接矩形并继续尝试与其余矩形合并；
/// - 容量已满 → 全体收敛为单一外包络。
pub fn merge_rect(rects: &mut Vec<Rect>, add: Rect, capacity: usize) {
    if add.w <= 0 || add.h <= 0 {
        return;
    }
    let mut candidate = add;
    let mut i = 0;
    while i < rects.len() {
        if intersects(rects[i], candidate) {
            candidate = union(rects[i], candidate);
            rects.swap_remove(i);
        } else {
            i += 1;
        }
    }
    if rects.len() >= capacity.max(1) {
        let mut envelope = candidate;
        for rect in rects.drain(..) {
            envelope = union(envelope, rect);
        }
        rects.push(envelope);
        return;
    }
    rects.push(candidate);
}

/// 把远端坐标矩形裁剪到桌面范围内；完全越界返回 None。
pub fn clamp_rect(rect: Rect, width: i32, height: i32) -> Option<Rect> {
    let x0 = rect.x.max(0);
    let y0 = rect.y.max(0);
    let x1 = (rect.x + rect.w).min(width);
    let y1 = (rect.y + rect.h).min(height);
    if x1 <= x0 || y1 <= y0 {
        return None;
    }
    Some(Rect {
        x: x0,
        y: y0,
        w: x1 - x0,
        h: y1 - y0,
    })
}

/// 从整幅 BGRA 源复制矩形到同尺寸暂存缓冲。
/// 调用方保证 rect 已裁剪、缓冲长度足够、stride = width * 4。
pub fn copy_rect_bgra(dst: &mut [u8], src: &[u8], stride: usize, rect: Rect) {
    let bpp = 4usize;
    let row_bytes = rect.w as usize * bpp;
    // 整行宽度（全屏/整行脏区）走一次性连续拷贝，省掉逐行分片开销。
    if rect.x == 0 && row_bytes == stride {
        let start = rect.y as usize * stride;
        let end = start + rect.h as usize * stride;
        if end <= dst.len() && end <= src.len() {
            dst[start..end].copy_from_slice(&src[start..end]);
            return;
        }
    }
    for row in 0..rect.h as usize {
        let offset = (rect.y as usize + row) * stride + rect.x as usize * bpp;
        let end = offset + row_bytes;
        if end > dst.len() || end > src.len() {
            break;
        }
        dst[offset..end].copy_from_slice(&src[offset..end]);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn r(x: i32, y: i32, w: i32, h: i32) -> Rect {
        Rect { x, y, w, h }
    }

    #[test]
    fn overlapping_rects_merge_into_envelope() {
        let mut rects = vec![r(0, 0, 10, 10)];
        merge_rect(&mut rects, r(5, 5, 10, 10), MAX_RECTS);
        assert_eq!(rects, vec![r(0, 0, 15, 15)]);
    }

    #[test]
    fn disjoint_rects_are_kept_separately() {
        let mut rects = vec![r(0, 0, 10, 10)];
        merge_rect(&mut rects, r(20, 20, 5, 5), MAX_RECTS);
        assert_eq!(rects.len(), 2);
    }

    #[test]
    fn capacity_overflow_collapses_to_envelope() {
        let mut rects: Vec<Rect> = (0..4).map(|i| r(i * 10, 0, 5, 5)).collect();
        merge_rect(&mut rects, r(100, 100, 5, 5), 2);
        assert_eq!(rects.len(), 1);
        assert_eq!(rects[0], r(0, 0, 105, 105));
    }

    #[test]
    fn clamp_drops_out_of_bounds() {
        assert_eq!(clamp_rect(r(-5, -5, 10, 10), 100, 100), Some(r(0, 0, 5, 5)));
        assert_eq!(clamp_rect(r(200, 200, 10, 10), 100, 100), None);
    }

    /// 本机基准：整幅 BGRA 拷贝耗时（发布构建下运行；仅打印，不做断言）。
    #[test]
    fn full_frame_copy_benchmark() {
        for (label, w, h) in [("1080p", 1920, 1080), ("1440p", 2560, 1440), ("4K", 3840, 2160)] {
            let stride = w * 4;
            let src = vec![0xA5u8; stride * h];
            let mut dst = vec![0u8; stride * h];
            let rect = r(0, 0, w as i32, h as i32);
            for _ in 0..5 {
                copy_rect_bgra(&mut dst, &src, stride, rect);
            }
            let mut samples = Vec::with_capacity(30);
            for _ in 0..30 {
                let start = std::time::Instant::now();
                copy_rect_bgra(&mut dst, &src, stride, rect);
                samples.push(start.elapsed().as_secs_f64() * 1000.0);
            }
            samples.sort_by(|a, b| a.partial_cmp(b).unwrap());
            let p50 = samples[samples.len() / 2];
            let p99 = samples[(samples.len() as f64 * 0.99) as usize];
            let mb = (stride * h) as f64 / 1_000_000.0;
            println!(
                "copy {label} {w}x{h} {mb:.1}MB p50={p50:.2}ms p99={p99:.2}ms max={:.2}ms",
                samples.last().unwrap()
            );
        }
    }

    #[test]
    fn copy_rect_copies_only_requested_region() {
        let stride = 4 * 4;
        let src: Vec<u8> = (0..16 * 4).collect();
        let mut dst = vec![0u8; 16 * 4];
        copy_rect_bgra(&mut dst, &src, stride, r(1, 1, 2, 2));
        assert_eq!(&dst[5 * 4..7 * 4], &src[5 * 4..7 * 4]);
        assert_eq!(&dst[9 * 4..11 * 4], &src[9 * 4..11 * 4]);
        assert_eq!(dst[0], 0);
        assert_eq!(dst[stride * 1], 0);
    }
}
