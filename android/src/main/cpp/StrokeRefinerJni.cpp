// Android glue for StrokeRefiner (the geometry shared with iOS, in
// ios/StrokeRefiner.{h,mm}). It does for a finished androidx.ink stroke what
// ios/StrokeRefinementController.mm does for a PencilKit one: decide whether
// the stroke is a shape and return its clean outline, or else return the
// stroke lightly smoothed. The thresholds below mirror that file's; keep the
// two in step.
#include <jni.h>

#include <algorithm>
#include <cmath>
#include <vector>

#include "StrokeRefiner.h"

using namespace StrokeRefiner;

namespace {

// --- Hold-to-snap (screen points / seconds)
const double kHoldRadiusPt = 5.0;
const double kHoldMinDuration = 0.30;
// Without a rest, only strokes clearly bigger than handwriting are looked at.
const double kUnheldMinDiagonalPt = 48.0;
// --- Sampling (screen points)
const double kSampleSpacingPt = 1.25;
const double kShapeSpacingPt = 3.0;
const size_t kMaxSamples = 8000;
// A smoothed stroke that barely differs from the original is not worth replacing.
const double kSmoothMinShiftPt = 0.05;

Sample lerp(const Sample &a, const Sample &b, double f) {
    Sample s = a;
    s.x = a.x + (b.x - a.x) * f;
    s.y = a.y + (b.y - a.y) * f;
    s.t = a.t + (b.t - a.t) * f;
    s.force = a.force + (b.force - a.force) * f;
    return s;
}

// The stroke at an even spacing along its length, ends included.
std::vector<Sample> resample(const std::vector<Sample> &raw, double spacing) {
    std::vector<Sample> out;
    out.push_back(raw.front());
    double carried = 0;
    for (size_t i = 1; i < raw.size(); i++) {
        const Sample &a = raw[i - 1], &b = raw[i];
        double len = std::hypot(b.x - a.x, b.y - a.y);
        if (len <= 0) continue;
        double at = spacing - carried;
        while (at <= len) {
            out.push_back(lerp(a, b, at / len));
            if (out.size() > kMaxSamples) return out;
            at += spacing;
        }
        carried = len - (at - spacing);
    }
    const Sample &end = raw.back();
    double tail = std::hypot(end.x - out.back().x, end.y - out.back().y);
    if (tail > 0.25 * spacing || out.size() < 2) out.push_back(end); else out.back() = end;
    return out;
}

double median(std::vector<double> values) {
    if (values.empty()) return 0;
    std::nth_element(values.begin(), values.begin() + values.size() / 2, values.end());
    return values[values.size() / 2];
}

// Result layout: [kind, x0, y0, t0, p0, x1, y1, t1, p1, ...]; kind 1 = shape, 2 = smoothed.
jfloatArray pack(JNIEnv *env, float kind, const std::vector<Sample> &samples) {
    std::vector<jfloat> flat;
    flat.reserve(1 + samples.size() * 4);
    flat.push_back(kind);
    for (const Sample &s : samples) {
        flat.push_back((jfloat)s.x);
        flat.push_back((jfloat)s.y);
        flat.push_back((jfloat)s.t);
        flat.push_back((jfloat)s.force);
    }
    jfloatArray result = env->NewFloatArray((jsize)flat.size());
    if (result) env->SetFloatArrayRegion(result, 0, (jsize)flat.size(), flat.data());
    return result;
}

} // namespace

extern "C" JNIEXPORT jfloatArray JNICALL
Java_com_pdfannotation_canvas_StrokeRefinerNative_refine(
    JNIEnv *env, jclass, jfloatArray jxs, jfloatArray jys, jfloatArray jts, jfloatArray jps,
    jfloat junit, jboolean shapes, jboolean smooth, jboolean linesOnly) {
    jsize n = env->GetArrayLength(jxs);
    if (n < 2 || env->GetArrayLength(jys) != n || env->GetArrayLength(jts) != n || env->GetArrayLength(jps) != n) return nullptr;
    double unit = junit;
    if (!std::isfinite(unit) || unit <= 0) return nullptr;

    std::vector<jfloat> xs(n), ys(n), ts(n), ps(n);
    env->GetFloatArrayRegion(jxs, 0, n, xs.data());
    env->GetFloatArrayRegion(jys, 0, n, ys.data());
    env->GetFloatArrayRegion(jts, 0, n, ts.data());
    env->GetFloatArrayRegion(jps, 0, n, ps.data());

    // The stroke as it was drawn, in time order (seconds since pen-down).
    std::vector<Sample> raw;
    raw.reserve(n);
    for (jsize i = 0; i < n; i++) {
        Sample s;
        s.x = xs[i];
        s.y = ys[i];
        s.t = ts[i];
        s.force = ps[i];
        s.w = s.h = 1;
        if (!raw.empty() && s.t < raw.back().t) return nullptr;   // not a time-ordered stroke
        raw.push_back(s);
    }

    std::vector<Sample> samples = resample(raw, kSampleSpacingPt * unit);
    if (samples.size() > kMaxSamples || samples.size() < 2) return nullptr;

    if (shapes) {
        Hold hold = trailingHold(raw, kHoldRadiusPt * unit);
        bool eligible = true;
        if (hold.duration < kHoldMinDuration) {
            hold.startTime = raw.back().t;
            double minX = samples[0].x, maxX = minX, minY = samples[0].y, maxY = minY;
            for (const Sample &s : samples) {
                minX = std::min(minX, s.x); maxX = std::max(maxX, s.x);
                minY = std::min(minY, s.y); maxY = std::max(maxY, s.y);
            }
            eligible = std::hypot(maxX - minX, maxY - minY) >= kUnheldMinDiagonalPt * unit;
        }
        if (eligible) {
            Shape shape = recognizeShape(pointsBefore(samples, hold.startTime), unit, linesOnly);
            if (shape.kind != ShapeKind::None) {
                std::vector<Vec> outline = shapeOutline(shape, kShapeSpacingPt * unit);
                if (outline.size() >= 2) {
                    // One even pressure for the whole shape: the stroke's median.
                    std::vector<double> forces;
                    for (const Sample &s : samples) forces.push_back(s.force);
                    double force = median(forces);
                    double duration = std::max(0.05, hold.startTime);
                    std::vector<Sample> clean;
                    clean.reserve(outline.size());
                    for (size_t i = 0; i < outline.size(); i++) {
                        Sample s;
                        s.x = outline[i].x;
                        s.y = outline[i].y;
                        s.t = duration * i / (outline.size() - 1);
                        s.force = force;
                        clean.push_back(s);
                    }
                    return pack(env, 1, clean);
                }
            }
        }
    }

    // Highlighter strokes are never smoothed.
    if (smooth && !linesOnly) {
        SmoothResult smoothed = smoothStroke(samples, unit);
        if (smoothed.samples.size() >= 2 && smoothed.maxShift >= kSmoothMinShiftPt * unit) {
            return pack(env, 2, smoothed.samples);
        }
    }
    return nullptr;
}
