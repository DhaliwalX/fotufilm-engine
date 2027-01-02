// A photograph taken again through a real lens (PortraitRays.slang and its helpers), held to optics anyone
// can check: published focal lengths, the thin-lens size of a blurred light, light kept, focus kept sharp.
//
//   test_portrait <shader_dir> <lens_dir>

#include "test_gpu.h"

#include "film/capi/film_portrait.h"

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <fstream>
#include <functional>
#include <sstream>
#include <string>
#include <vector>

namespace {

int g_failures = 0;

void check(bool ok, const char* what, double got, double wanted) {
    std::printf("%s %s: %.4f (%.4f)\n", ok ? "ok  " : "FAIL", what, got, wanted);
    if (!ok) ++g_failures;
}
void near(const char* what, double got, double wanted, double slack) { check(std::fabs(got - wanted) <= slack, what, got, wanted); }

ff_taking_lens_t load(const std::string& path, ff_taking_lens_info_t& info) {
    std::ifstream file(path); std::stringstream text; text << file.rdbuf();
    const std::string json = text.str(); ff_taking_lens_t lens = nullptr;
    if (ff_taking_lens_create(json.data(), json.size(), &lens) != FF_OK || ff_taking_lens_info(lens, &info) != FF_OK) {
        std::printf("FAIL %s: %s\n", path.c_str(), ff_portrait_last_error()); ++g_failures; return nullptr;
    }
    return lens;
}

constexpr int W = 900, H = 600;

struct Scene {
    std::vector<float> rgba = std::vector<float>(size_t(W) * H * 4, 1.f), inverse = std::vector<float>(size_t(W) * H);
    Scene(const std::function<float(int, int)>& light, const std::function<float(int, int)>& metres) {
        for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) {
            const size_t i = size_t(y) * W + x;
            for (int c = 0; c < 3; ++c) rgba[i * 4 + c] = light(x, y);
            inverse[i] = 1.f / metres(x, y);
        }
    }
};

struct Camera {
    ff_portrait_t portrait; ff_taking_lens_t lens; ff_taking_lens_info_t info;

    bool set(const Scene& s, const std::vector<float>* larger = nullptr, float refinement = 0) const {
        ff_portrait_photo_t p{};
        p.outline_rgba = s.rgba.data(); p.outline_width = W; p.outline_height = H;
        p.rgba = larger ? larger->data() : s.rgba.data(); p.width = larger ? W * 2 : W; p.height = larger ? H * 2 : H;
        p.inverse_depth = s.inverse.data(); p.depth_width = W; p.depth_height = H;
        p.focal_over_width = info.focal_length / 36.f; p.pupil_radius = info.focal_length / info.max_aperture / 2000.f;
        p.edge_refinement = refinement;
        if (ff_portrait_set_photo(portrait, &p) == FF_OK) return true;
        std::printf("FAIL set photo: %s\n", ff_portrait_last_error()); ++g_failures; return false;
    }
    /// The green record of a finished picture.
    std::vector<float> shoot(float f_number, float focus, float flare = 0, int scale = 1, ff_portrait_result_t* result = nullptr,
                             ff_portrait_progress_t progress = nullptr) const {
        ff_portrait_settings_t s{}; s.f_number = f_number; s.focus_metres = focus; s.flare = flare; s.rays = 1040;
        std::vector<float> out(size_t(W) * H * 4 * scale * scale), green(size_t(W) * H * scale * scale);
        ff_portrait_result_t r{};
        if (ff_portrait_render(portrait, lens, &s, out.data(), progress, nullptr, &r) != FF_OK) { std::printf("FAIL render: %s\n", ff_portrait_last_error()); ++g_failures; }
        for (size_t i = 0; i < green.size(); ++i) green[i] = out[i * 4 + 1];
        if (result) *result = r;
        return green;
    }
};

double mean(const std::vector<float>& a, int w, int x0, int y0, int x1, int y1) {
    double sum = 0; for (int y = y0; y < y1; ++y) for (int x = x0; x < x1; ++x) sum += a[size_t(y) * w + x];
    return sum / ((x1 - x0) * double(y1 - y0));
}

void testWhite(const Camera& c) {
    if (!c.set(Scene([](int, int) { return 1.f; }, [](int, int) { return 2.f; }))) return;
    ff_portrait_result_t r{};
    const auto open = c.shoot(0, 2, 0, 1, &r), stopped = c.shoot(8, 2);
    near("a white scene stays as bright in the middle", mean(open, W, 420, 270, 480, 330), 1, .01);
    near("and stopped down", mean(stopped, W, 420, 270, 480, 330), 1, .01);
    const double corner = mean(open, W, 10, 10, 50, 50), closed = mean(stopped, W, 10, 10, 50, 50);
    check(corner < .8, "wide open the corners darken", corner, .8);
    check(closed > corner + .1, "stopping down brings them back", closed, corner);
    near("the lens covers its own frame", r.coverage, 1, .02);
    near("no seam between tiles", mean(open, W, 300, 252, 600, 256) / mean(open, W, 300, 256, 600, 260), 1, .004);
    const auto flared = c.shoot(0, 2, .015f);
    const double veil = mean(flared, W, 420, 270, 480, 330);
    check(veil > 1.0005 && veil < 1.1, "reflections between the glasses add a little light", veil, 1.02);
}

void testBlur(const Camera& c) {
    // A light far behind the subject spreads into a disc of the size a thin lens gives it, and keeps its light.
    const auto spot = [](int x, int y) { return std::abs(x - W / 2) < 3 && std::abs(y - H / 2) < 3 ? 100.f : 0.f; };
    if (!c.set(Scene(spot, [](int, int) { return 10.f; }))) return;
    const float n = c.info.max_aperture, z = 1.5f;
    const auto out = c.shoot(n, z);
    double in = 0, sum = 0, peak = mean(out, W, W / 2 - 3, H / 2 - 3, W / 2 + 3, H / 2 + 3), area = 0;
    for (int y = 0; y < H; ++y) for (int x = 0; x < W; ++x) { in += spot(x, y); const float v = out[size_t(y) * W + x]; sum += v; area += v > peak / 2; }
    const double f = c.info.focal_length, disc = f * f / n * (10000. - z * 1000) / (10000. * (z * 1000 - f)) * W / 36;
    near("a blurred light is as wide as optics says", 2 * std::sqrt(area / M_PI), disc, disc * .06);
    near("and as bright in all", sum / in, 1, .03);
    const auto sharp = c.shoot(n, 10);
    check(mean(sharp, W, W / 2 - 1, H / 2 - 1, W / 2 + 1, H / 2 + 1) > 70, "focused on, it is a point again", mean(sharp, W, W / 2 - 1, H / 2 - 1, W / 2 + 1, H / 2 + 1), 100);
}

void testSubject(const Camera& c) {
    // A striped card at 1 m in front of a striped wall at 6 m.
    const auto card = [](int x, int y) { return x > 300 && x < 600 && y > 150 && y < 450; };
    const Scene scene([&](int x, int) { return card(x, 300) ? (x / 6 % 2 ? .8f : .2f) : (x / 6 % 2 ? .6f : .1f); }, [&](int x, int y) { return card(x, y) ? 1.f : 6.f; });
    if (!c.set(scene)) return;
    const auto swing = [&](const std::vector<float>& a, int x0, int x1, int y0, int y1) {
        double s = 0; const double m = mean(a, W, x0, y0, x1, y1);
        for (int y = y0; y < y1; ++y) for (int x = x0; x < x1; ++x) s += std::fabs(a[size_t(y) * W + x] - m);
        return s / ((x1 - x0) * double(y1 - y0)) / m;
    };
    const auto on_card = c.shoot(2, 1), on_wall = c.shoot(2, 6);
    check(swing(on_card, 400, 500, 250, 350) > .4, "the card in focus keeps its stripes", swing(on_card, 400, 500, 250, 350), .6);
    check(swing(on_card, 150, 250, 250, 350) < .08, "the wall behind it loses them", swing(on_card, 150, 250, 250, 350), 0);
    check(swing(on_wall, 400, 500, 250, 350) < .08, "focused on the wall the card loses them", swing(on_wall, 400, 500, 250, 350), 0);
    check(swing(on_wall, 150, 250, 250, 350) > .4, "and the wall keeps them", swing(on_wall, 150, 250, 250, 350), .7);
    bool finite = true; for (float v : on_wall) finite = finite && std::isfinite(v) && v >= 0;
    check(finite, "every pixel is light", finite, 1);
}

void testSlidingEdge(const Camera& c) {
    // A card at 1 m whose distances already slide towards the wall just inside its edge, as depth maps do.
    const auto stripes = [](int, int y) { return y / 6 % 2 ? .8f : .2f; };
    const Scene scene(stripes, [](int x, int y) {
        const int in = std::min({x - 300, 599 - x, y - 100, 499 - y});
        return in < 0 ? 6.f : in < 14 ? 1.2f - .2f * in / 14 : 1.f;
    });
    if (!c.set(scene)) return;
    const auto out = c.shoot(1.4f, 1);
    double s = 0; for (int y = 252; y < 348; ++y) for (int x = 305; x < 311; ++x) s += std::fabs(out[size_t(y) * W + x] - .5) / 96 / 6;
    check(s > .2, "the edge of the card in focus stays sharp", s, .3);
}

void testEdgeRefinement(const Camera& c) {
    // Strands that stand out of a card, which its depth says nothing of: a wider band finds more of them.
    const auto card = [](int x, int y) { return x > 300 && x < 600 && y > 150 && y < 450; };
    const Scene scene([&](int x, int y) { return card(x, y) || (x >= 600 && x < 614 && y > 200 && y < 400 && y % 10 < 3) ? .8f : .1f; },
                      [&](int x, int y) { return card(x, y) ? 1.f : 6.f; });
    double found[3];
    for (int i = 0; i < 3; ++i) {
        if (!c.set(scene, nullptr, float(i - 1))) return;
        const auto out = c.shoot(1.4f, 1);
        found[i] = 0; for (int y = 220; y < 380; ++y) if (y % 10 == 1) for (int x = 602; x < 612; ++x) found[i] += (out[size_t(y) * W + x] - out[size_t(y + 5) * W + x]) / 160;
    }
    check(found[1] > found[0] + .03, "the usual band keeps strands that a cut along the depth loses", found[1], found[0]);
    check(found[2] > found[1] + .03, "and a wider one keeps more", found[2], found[1]);
}

void testLarger(const Camera& c) {
    // The photograph kept at twice the size its outlines were worked out on: finer stripes come through.
    const auto stripe = [](int x) { return x / 2 % 2 ? .8f : .2f; };
    std::vector<float> larger(size_t(W) * H * 16, 1.f);
    for (int y = 0; y < H * 2; ++y) for (int x = 0; x < W * 2; ++x) for (int k = 0; k < 3; ++k) larger[(size_t(y) * W * 2 + x) * 4 + k] = stripe(x);
    if (!c.set(Scene([](int, int) { return .5f; }, [](int, int) { return 3.f; }), &larger)) return;
    const auto out = c.shoot(5.6f, 3, 0, 2); double s = 0;
    for (int y = 580; y < 620; ++y) for (int x = 880; x < 920; ++x) s += std::fabs(out[size_t(y) * W * 2 + x] - .5) / 1600;
    check(s > .12, "detail only the larger copy holds is kept", s, .3);
    near("at the same brightness", mean(out, W * 2, 880, 580, 920, 620), .5, .01);
}

void testPart(const Camera& c) {
    // A part has the pixels the whole picture has there.
    if (!c.set(Scene([](int x, int y) { return (x / 9 + y / 7) % 2 ? 3.f : .1f; }, [](int x, int) { return x > 400 ? 1.f : 6.f; }))) return;
    ff_portrait_settings_t s{}; s.f_number = 2; s.focus_metres = 1; s.flare = -1; s.rays = 130; s.width = W; s.height = H;
    std::vector<float> whole(size_t(W) * H * 4);
    bool ok = ff_portrait_render(c.portrait, c.lens, &s, whole.data(), nullptr, nullptr, nullptr) == FF_OK;
    constexpr int X = 333, Y = 101, PW = 210, PH = 300;
    s.part_x = X; s.part_y = Y; s.part_width = PW; s.part_height = PH;
    std::vector<float> part(size_t(PW) * PH * 4);
    ok = ok && ff_portrait_render(c.portrait, c.lens, &s, part.data(), nullptr, nullptr, nullptr) == FF_OK;
    double most = 0;
    for (int y = 0; y < PH; ++y) for (int x = 0; x < PW * 4; ++x)
        most = std::max(most, double(std::fabs(part[size_t(y) * PW * 4 + x] - whole[(size_t(Y + y) * W + X) * 4 + x])));
    check(ok && most < 1e-5, "a part is the whole's own pixels", most, 0);
    s.part_x = W - 10;
    check(ff_portrait_render(c.portrait, c.lens, &s, part.data(), nullptr, nullptr, nullptr) != FF_OK, "a part outside the picture is refused", 1, 1);
}

void testDepth(const Camera& c) {
    // A bright patch near the stored picture's right edge is at the top once it is turned to the left.
    std::vector<float> rgba(size_t(200) * 100 * 4, .1f), planes(3 * 50 * 100);
    for (int y = 40; y < 60; ++y) for (int x = 180; x < 200; ++x) for (int k = 0; k < 3; ++k) rgba[(size_t(y) * 200 + x) * 4 + k] = 1;
    check(ff_portrait_depth_input(rgba.data(), 200, 100, 1, 50, 100, planes.data()) == FF_OK, "a depth model is shown the picture", 1, 1);
    check(planes[3 * 50 + 25] > planes[96 * 50 + 25] + .2f, "turned upright", planes[3 * 50 + 25], planes[96 * 50 + 25]);
    // And its answer comes back where the light was: a near patch at the top goes to the right edge.
    std::vector<float> canonical(50 * 100, 4.f), inverse(50 * 100);
    for (int y = 0; y < 10; ++y) for (int x = 20; x < 30; ++x) canonical[size_t(y) * 50 + x] = 1;
    ff_portrait_inverse_depth(canonical.data(), 50, 100, 1, 1, inverse.data());
    near("distances turn back", inverse[25 * 100 + 97], 1 / (1 * 2.), .001);  // a width of 100 stored is 50 upright: twice the focal length over it
    near("and scale with the focal length", inverse[25 * 100 + 3], 1 / (4 * 2.), .001);

    const Scene scene([](int x, int y) { return x > 300 && x < 600 && y > 150 && y < 450 ? .8f : .1f; },
                      [](int x, int y) { return x > 300 && x < 600 && y > 150 && y < 450 ? 1.f : 6.f; });
    if (!c.set(scene)) return;
    float metres = 0;
    ff_portrait_distance(c.portrait, .5f, .5f, &metres); near("a point's distance", metres, 1, .02);
    ff_portrait_distance(c.portrait, .1f, .5f, &metres); near("and another's", metres, 6, .1);
    std::vector<float> view(size_t(W) * H * 4);
    ff_portrait_depth_picture(c.portrait, 6, .025f, FF_DEPTH_GREY, view.data());
    const auto at = [&](int x, int y, int k) { return view[(size_t(y) * W + x) * 4 + k]; };
    check(at(450, 300, 1) > at(90, 300, 1) + .2f, "near is lighter than far", at(450, 300, 1), at(90, 300, 1));
    check(at(90, 300, 0) > at(90, 300, 2) * 1.5f, "what is in focus takes a colour", at(90, 300, 0), at(90, 300, 2));
    near("what is not stays grey", at(450, 300, 0), at(450, 300, 2), 1e-4);
    for (const auto colors : {FF_DEPTH_RAINBOW, FF_DEPTH_HEAT, FF_DEPTH_OCEAN}) {
        ff_portrait_depth_picture(c.portrait, 100, .025f, colors, view.data());
        double apart = 0, most = 0; for (int k = 0; k < 3; ++k) { apart += std::fabs(at(450, 300, k) - at(90, 300, k)); most = std::max({most, double(at(450, 300, k)), double(at(90, 300, k))}); }
        check(apart > .3 && most <= 1, "near and far take colours of their own", apart, 1);
    }
    ff_portrait_depth_picture(c.portrait, 2, .025f, FF_DEPTH_FOCUS, view.data());
    check(at(450, 300, 0) > 2 * at(450, 300, 2) && at(90, 300, 2) > 2 * at(90, 300, 0), "in front of the focus is warm, behind it cool", at(450, 300, 0) / at(450, 300, 2), at(90, 300, 2) / at(90, 300, 0));
}

void testCrops() {
    // However the stored picture is turned, a crop is the whole picture's corner, closer.
    std::vector<float> rgba(size_t(240) * 160 * 4);
    for (int y = 0; y < 160; ++y) for (int x = 0; x < 240; ++x) for (int k = 0; k < 3; ++k) rgba[(size_t(y) * 240 + x) * 4 + k] = .05f + .3f * x / 240 + .15f * y / 160;
    for (uint32_t turns = 0; turns < 4; ++turns) {
        const int w = turns & 1 ? 80 : 120, h = turns & 1 ? 120 : 80;
        std::vector<float> whole(size_t(w) * h * 3), crop(whole.size());
        ff_portrait_depth_input(rgba.data(), 240, 160, turns, w, h, whole.data());
        double worst = 0;
        for (uint32_t k = 0; k < FF_PORTRAIT_DEPTH_CROPS; ++k) {
            ff_portrait_depth_crop_input(rgba.data(), 240, 160, turns, k, w, h, crop.data());
            for (int y = 5; y < h - 5; y += 5) for (int x = 5; x < w - 5; x += 5) {
                const double u = (k & 1 ? .4 : 0) + .6 * (x + .5) / w, v = (k >> 1 ? .4 : 0) + .6 * (y + .5) / h;
                worst = std::max(worst, std::fabs(double(crop[size_t(y) * w + x]) - whole[size_t(v * h) * w + size_t(u * w)]));
            }
        }
        near("a crop shows its corner", worst, 0, .012);
    }

    // Crops that are off by a factor keep the whole's distances and give their own outline.
    const int w = 64, h = 48; std::vector<float> whole(size_t(w) * h), crops(whole.size() * 4), out(whole.size() * 4);
    for (int y = 0; y < h; ++y) for (int x = 0; x < w; ++x) {
        whole[size_t(y) * w + x] = float(1 + 3 * std::clamp(((x + .5) / w - .531) * 16 + .5, 0., 1.));
        for (int k = 0; k < 4; ++k) crops[(size_t(k) * h + y) * w + x] = (k + 1) * ((k & 1 ? .4 : 0) + .6 * (x + .5) / w < .531 ? 1.f : 4.f);
    }
    check(ff_portrait_merge_depth(whole.data(), crops.data(), w, h, out.data()) == FF_OK, "crops are merged", 1, 1);
    const auto row = [&](int x) { return double(out[size_t(h) * 2 * w + x]); };
    near("near stays as far as it was", row(10), 1, .03); near("and so does far", row(118), 4, .1);
    near("no seam where crops begin and end", row(54) / row(44), 1, .1);
    check(row(70) - row(66) > 1.6, "the outline is the crops'", row(70) - row(66), 1.6);
}

void testCancel(const Camera& c) {
    ff_portrait_result_t r{};
    c.shoot(2, 1, 0, 1, &r, [](double, void*) -> int32_t { return 0; });
    check(r.cancelled != 0, "a render stops when asked", r.cancelled, 1);
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) { std::printf("usage: test_portrait <shader_dir> <lens_dir>\n"); return 2; }
    const std::string lenses = argv[2];
    Camera c{}; ff_taking_lens_info_t info{};
    const struct { const char* file; double focal, slack; } published[] = {{"helios-44-2", 58.6, .1}, {"planar-50-1.4", 50, .2}, {"speed-panchro-50-2", 50, .6}};
    for (const auto& p : published) if (auto l = load(lenses + "/" + p.file + ".json", info)) { near(p.file, info.focal_length, p.focal, p.slack); ff_taking_lens_destroy(l); }
    ff_taking_lens_t none = nullptr;
    for (const char* bad : {"", "{}", "{\"name\":\"x\",\"max_aperture\":2,\"frame\":[36,24],\"surfaces\":[{\"r\":0,\"t\":1}]}"})
        check(ff_taking_lens_create(bad, std::string(bad).size(), &none) != FF_OK, "a broken prescription is refused", 1, 1);
    testCrops();

    if (ff_portrait_create(test_gpu_backend(argv[1]), argv[1], &c.portrait) != FF_OK) { std::printf("no GPU: %s\n", ff_portrait_last_error()); return 1; }
    if ((c.lens = load(lenses + "/planar-50-1.4.json", c.info))) {
        testWhite(c); testBlur(c); testSubject(c); testSlidingEdge(c); testEdgeRefinement(c); testLarger(c); testPart(c); testDepth(c); testCancel(c);
        ff_taking_lens_destroy(c.lens);
    }
    ff_portrait_destroy(c.portrait);
    std::printf(g_failures ? "%d failed\n" : "all passed\n", g_failures);
    return g_failures ? 1 : 0;
}
