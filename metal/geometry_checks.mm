#include "geometry_checks.hpp"
#include "scene_gpu.hpp"
#include "pt_version.hpp"

#import <Foundation/Foundation.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <cstdio>
#include <utility>
#include <limits>
#include <optional>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
using namespace pt;
using namespace pt::metal;

struct Query {
    std::string label;
    Ray ray;
    float nearT = 0, farT = 100;
    std::optional<int> originalId, packedId;
    std::optional<double> analyticT;
};

struct Fixture {
    std::string name;
    Scene scene;
    std::vector<Query> queries;
};

Fixture fixture(std::string name) {
    Fixture f{};
    f.name = std::move(name);
    f.scene.camera = {{0, 0, 3}, {0, 0, 0}, {0, 1, 0}, 45};
    f.scene.materials.push_back({{0.5, 0.5, 0.5}, {}});
    return f;
}

std::vector<Fixture> make_fixtures() {
    Fixture empty = fixture("empty");
    empty.queries.push_back({"empty_scene", {{0,0,3}, {0,0,-1}}, 0, 10, -1, -1});
    Fixture named = fixture("analytic");
    auto& s = named.scene;
    // Give the typed echo nonzero material type, roughness, IOR and environment words.
    s.materials[0] = {{0.41,0.27,0.19}, {}, MaterialType::Metal, 0.34, 1.56};
    s.environment = {0.012, 0.034, 0.056};
    s.primitives.push_back(Primitive::sphere({0,0,0}, 1, 0));
    s.primitives.push_back(s.primitives.front()); // equal distance: lower ID wins
    s.primitives.push_back(Primitive::triangle({3,0,0}, {4,0,0}, {3,1,0}, 0));
    s.primitives.push_back(Primitive::triangle({10,0,0}, {11,0,0}, {12,0,0}, 0));
    for (int i = 0; i != 3; ++i)
        addRectangleLight(s, {5.0 + 4*i,2,0}, {1,0,0}, {0,1,0}, {2.0+i,3.0+i,4.0+i});

    auto add = [&](const char* label, Vec3 origin, Vec3 direction, float lo, float hi, int id) {
        named.queries.push_back({label, {origin,direction}, lo, hi, id, id});
    };
    add("sphere_front_tie", {0,0,3}, {0,0,-1}, 0, 5, 0);
    add("sphere_inside_nonunit", {0,0,0}, {2,0,0}, 0, 1, 0);
    add("sphere_exact_tangent", {1,0,3}, {0,0,-1}, 0, 6, 0);
    add("slab_parallel_outside", {-2,0,3}, {-0.0,0,-1}, 0, 8, -1);
    add("finite_before_surface", {0,0,3}, {0,0,-1}, 0, 1.75f, -1);
    add("finite_includes_surface", {0,0,3}, {0,0,-1}, 0, 2.25f, 0);
    add("invalid_interval", {0,0,3}, {0,0,-1}, 2.5f, 2.25f, -1);
    add("triangle_near_edge_inside", {3.49998,0.5,2}, {0,0,-1}, 0, 3, 2);
    add("triangle_near_edge_outside", {3.50002,0.5,2}, {0,0,-1}, 0, 3, -1);
    add("triangle_far_open", {3.25,0.25,2}, {0,0,-1}, 0, 2, -1);
    add("triangle_near_open", {3.25,0.25,2}, {0,0,-1}, 2, 3, -1);
    add("triangle_back", {3.25,0.25,-2}, {0,0,1}, 0, 3, 2);
    add("degenerate_triangle", {11,0,2}, {0,0,-1}, 0, 3, -1);
    add("rectangle_emitter", {5.75,2.25,2}, {0,0,-1}, 0, 3, 4);
    add("nearly_parallel_triangle", {3.125,0.25,0x1p-18}, {0.25,0,-0x1p-18}, 0, 2, 2);

    Fixture quantized = fixture("quantization");
    // z rounds from a source double just above 1 to exactly 1 in binary32.
    // The nearest t then moves from inside the open interval onto its far end.
    constexpr double z = 1.0 + 0x1p-27;
    quantized.scene.primitives.push_back(Primitive::triangle({-1,-1,z}, {1,-1,z}, {0,1,z}, 0));
    quantized.queries.push_back({"endpoint_rounding", {{0,0,2}, {0,0,-1}}, 0, 1, 0, -1});

    Fixture corpus = fixture("lab");
    corpus.scene = makeScene("lab");
    for (unsigned i = 0; i != 397; ++i) {
        const double u = sample1D(i, 0, 0, 73401);
        const double v = sample1D(i, 0, 1, 73401);
        Ray ray = corpus.scene.camera.ray(u, v, 4.0/3.0);
        const float hi = i % 3 == 0 ? float(3 + 7 * sample1D(i, 0, 2, 73401)) : 100.f;
        corpus.queries.push_back({"camera_" + std::to_string(i), ray, 0, hi, {}, {}});
    }
    std::vector<Fixture> fixtures{std::move(empty), std::move(named), std::move(quantized), std::move(corpus)};
    for (double radius : {0x1p-10, 1.0, 0x1p10}) {
        Fixture f = fixture("tangent_r" + std::to_string(radius));
        f.scene.primitives.push_back(Primitive::sphere({}, radius, 0));
        auto chord = [&](const char* label, double x, float lo, float hi, int id,
                         std::optional<double> t = {}) {
            f.queries.push_back({label, {{x*radius,0,radius},{0,0,-radius}}, lo, hi, id, id, t});
        };
        chord("interior", 1, 0, 2, 0, 1);
        chord("lower", 1, 1, 2, -1);
        chord("upper", 1, 0, 1, -1);
        chord("outside", 1, 2, 3, -1);
        constexpr double x = 1 - 0x1p-10;
        const double dz = std::sqrt((1-x)*(1+x));
        chord("near_tangent_entry", x, 0, 1, 0, 1-dz);
        chord("near_tangent_exit", x, 1, 2, 0, 1+dz);
        chord("near_miss", 1 + 0x1p-10, 0, 2, -1);
        fixtures.push_back(std::move(f));
    }
    return fixtures;
}

Vec3 xyz(PtF4 v) { return {v.x, v.y, v.z}; }
PtF4 f4(Vec3 v, float w) { return {float(v.x), float(v.y), float(v.z), w}; }

std::vector<Primitive> unpack_primitives(const PackedScene& p) {
    std::vector<Primitive> out;
    for (const PtPrimitive& v : p.primitives) {
        const int mat = static_cast<int>(v.meta.y);
        if (v.meta.x == 0)
            out.push_back(Primitive::sphere(xyz(v.a), v.a.w, mat));
        else if (v.meta.x == 1)
            out.push_back(Primitive::triangle(xyz(v.a), xyz(v.b), xyz(v.c), mat));
        else
            throw std::runtime_error("unknown packed primitive kind");
    }
    return out;
}

struct Reference {
    bool closest{}, any{};
    Hit h;
    int id() const { return closest ? h.primitive : -1; }
};

Reference reference(const Intersector& index, const Ray& ray, float lo, float hi) {
    Reference ref;
    TraceStats stats{};
    ref.closest = index.closest(ray, lo, hi, ref.h, stats);
    ref.any = index.any(ray, lo, hi, stats);
    return ref;
}

NSString* ns(const std::string& text) { return [NSString stringWithUTF8String:text.c_str()]; }
void demand(bool value, const std::string& why) {
    if (!value) throw std::runtime_error(why);
}

id<MTLComputePipelineState> pipeline(const Context& ctx, NSString* name) {
    auto fn = [ctx.library newFunctionWithName:name];
    if (!fn) throw std::runtime_error(std::string("missing kernel ") + name.UTF8String);
    NSError* error = nil;
    auto state = [ctx.device newComputePipelineStateWithFunction:fn error:&error];
    if (!state) throw std::runtime_error(error.localizedDescription.UTF8String ?: "pipeline creation failed");
    return state;
}

id<MTLBuffer> make_buffer(const Context& ctx, const void* bytes, size_t length) {
    id<MTLBuffer> buffer = bytes
        ? [ctx.device newBufferWithBytes:bytes length:length options:MTLResourceStorageModeShared]
        : [ctx.device newBufferWithLength:length options:MTLResourceStorageModeShared];
    if (!buffer) throw std::runtime_error("failed to allocate geometry-check buffer");
    return buffer;
}

void execute(id<MTLCommandBuffer> cb, id<MTLComputeCommandEncoder> enc,
             id<MTLComputePipelineState> state, NSUInteger count) {
    demand(enc != nil && cb != nil && count != 0, "invalid geometry-check dispatch");
    const NSUInteger width = std::min<NSUInteger>(32, state.maxTotalThreadsPerThreadgroup);
    [enc dispatchThreadgroups:MTLSizeMake((count+width-1)/width,1,1)
        threadsPerThreadgroup:MTLSizeMake(width,1,1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted)
        throw std::runtime_error(cb.error.localizedDescription.UTF8String ?: "geometry check command failed");
}

using Words = std::array<uint32_t,4>;

template<class T>
void append_record(std::vector<Words>& out, const std::vector<T>& records, unsigned lane) {
    static_assert(sizeof(T) % sizeof(Words) == 0);
    const size_t first = out.size();
    out.resize(first + sizeof(T)/sizeof(Words));
    if (!records.empty()) {
        const size_t indices[] = {0, records.size()/2, records.size()-1};
        std::memcpy(out.data()+first, &records[indices[lane]], sizeof(T));
    }
}

void check_echo(const Context& ctx, const PackedScene& scene, const GpuScene& gpu,
                id<MTLComputePipelineState> state) {
    std::vector<Words> expected;
    append_record(expected, std::vector<PtSceneInfo>{scene.info}, 0);
    for (unsigned lane = 0; lane < 3; ++lane) {
        append_record(expected, scene.primitives, lane);
        append_record(expected, scene.nodes, lane);
        const size_t count = scene.indices.size();
        const size_t at = !count || !lane ? 0 : lane == 1 ? count/2 : count-1;
        expected.push_back({count ? scene.indices[at] : 0u, 0, 0, 0});
        append_record(expected, scene.materials, lane);
        append_record(expected, scene.lights, lane);
    }
    demand(expected.size() == 55, "scene echo layout must hold 55 uint4 records");
    auto output = make_buffer(ctx, nullptr, expected.size() * sizeof(Words));
    std::memset(output.contents, 0xa5, output.length);
    id<MTLCommandBuffer> cb = [ctx.queue commandBuffer];
    auto enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:state];
    bind_scene(enc, gpu);
    [enc setBuffer:output offset:0 atIndex:6];
    execute(cb, enc, state, 3);
    const auto *bytes = static_cast<const uint32_t*>(output.contents);
    for (size_t i = 0; i < expected.size(); ++i)
        for (size_t j = 0; j < 4; ++j)
            demand(bytes[4*i+j] == expected[i][j], "scene ABI echo vector " + std::to_string(i) +
                   " word " + std::to_string(j) + " expected " + std::to_string(expected[i][j]) +
                   " actual " + std::to_string(bytes[4*i+j]));
}

template<class Test>
void reject(const char* diagnostic, Test test) {
    try { test(); }
    catch (const std::invalid_argument& error) {
        demand(std::string(error.what()).find(diagnostic) != std::string::npos,
               std::string("wrong rejection, expected ") + diagnostic + " actual " + error.what());
        return;
    }
    throw std::runtime_error(std::string("malformed upload accepted, expected ") + diagnostic);
}

void check_rejections(const Context& ctx, const PackedScene& scene, const GpuScene& gpu) {
    auto truncated = scene;
    truncated.primitives.pop_back();
    reject("scene count mismatch", [&]{ validate_scene(truncated); });
    auto invalidIndex = scene;
    invalidIndex.indices.front() = UINT32_MAX;
    reject("scene primitive index out of range", [&]{ validate_scene(invalidIndex); });
    auto shortBuffer = gpu;
    shortBuffer.primitives = make_buffer(ctx, nullptr, sizeof(PtPrimitive)-1);
    auto cb = [ctx.queue commandBuffer];
    auto enc = [cb computeCommandEncoder];
    reject("scene buffer is truncated or missing", [&]{ bind_scene(enc, shortBuffer); });
    [enc endEncoding]; // Rejected on the host. Never commit this intentionally invalid test.
}

struct QueryResult {
    std::vector<PtHit> hits;
    std::array<uint32_t,3> counters{};
};

QueryResult dispatch_queries(const Context& ctx, const GpuScene& gpu, const std::vector<PtRay>& rays,
                             uint32_t accel, id<MTLComputePipelineState> state,
                             std::array<uint32_t,3> initial = {}, std::array<uint32_t,3> expected = {}) {
    const uint32_t count = static_cast<uint32_t>(rays.size());
    auto padded = rays;
    padded.resize(rays.size()+32);
    auto in = make_buffer(ctx, padded.data(), padded.size()*sizeof(PtRay));
    auto out = make_buffer(ctx, nullptr, padded.size()*sizeof(PtHit));
    std::memset(out.contents, 0xd6, out.length);
    QueryResult result;
    auto errors = make_buffer(ctx, initial.data(), sizeof(initial));
    const PtU4 options{count, accel, 0, 0};
    auto cb = [ctx.queue commandBuffer];
    auto enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:state];
    bind_scene(enc, gpu);
    [enc setBuffer:in offset:0 atIndex:6];
    [enc setBuffer:out offset:0 atIndex:7];
    [enc setBytes:&options length:sizeof(options) atIndex:8];
    [enc setBuffer:errors offset:0 atIndex:9];
    execute(cb, enc, state, count);
    std::memcpy(result.counters.data(), errors.contents, sizeof(result.counters));
    demand(result.counters == expected,
           "GPU counters [index,stack,nonfinite] actual " + std::to_string(result.counters[0]) + "," +
           std::to_string(result.counters[1]) + "," + std::to_string(result.counters[2]));
    result.hits.resize(count);
    std::memcpy(result.hits.data(), out.contents, count*sizeof(PtHit));
    const auto* guard = static_cast<const uint8_t*>(out.contents) + count*sizeof(PtHit);
    demand(std::all_of(guard, guard + 32*sizeof(PtHit), [](uint8_t b){ return b == 0xd6; }),
           "geometry query wrote past the active ray count");
    return result;
}

struct MaxErrors {
    double t{}, normal{}, position{};
    void add(double dt, double dn, double dp) {
        t = std::max(t, dt);
        normal = std::max(normal, dn);
        position = std::max(position, dp);
    }
    NSDictionary* json() const {
        return @{@"t_abs": @(t), @"normal_l2": @(normal), @"position_l2": @(position)};
    }
};

int gpu_id(const PtHit& h) { return h.meta.x == UINT32_MAX ? -1 : static_cast<int>(h.meta.x); }

void check_hit(const Reference& ref, const PtHit& actual, MaxErrors& observed, const std::string& label) {
    const int id = gpu_id(actual);
    demand(ref.id() == id, label + " primitive expected " + std::to_string(ref.id()) +
           " actual " + std::to_string(id));
    demand(actual.meta.w == uint32_t(ref.any), label + " any-hit expected " + std::to_string(ref.any) +
           " actual " + std::to_string(actual.meta.w));
    if (!ref.closest) {
        demand(actual.meta.y == UINT32_MAX, label + " miss material expected UINT32_MAX actual " +
               std::to_string(actual.meta.y));
        return;
    }
    demand(actual.meta.y == uint32_t(ref.h.material) && actual.meta.z == uint32_t(ref.h.frontFace),
           label + " material/front expected " + std::to_string(ref.h.material) + "/" +
           std::to_string(ref.h.frontFace) + " actual " + std::to_string(actual.meta.y) + "/" +
           std::to_string(actual.meta.z));
    const double dt = std::abs(double(actual.normalT.w) - ref.h.t);
    const double dn = length(xyz(actual.normalT) - ref.h.normal);
    const double dp = length(xyz(actual.position) - ref.h.position);
    constexpr double unit = std::numeric_limits<float>::epsilon();
    const double tLimit = 64 * unit * std::max(1.0, std::abs(ref.h.t));
    // Position inherits t error along a ray, while unit normals amplify position
    // error by the inverse sphere radius (smallest radius in Lab is 0.11).
    const double pLimit = 96 * unit * std::max({1.0, std::abs(ref.h.t), length(ref.h.position)});
    const double nLimit = 768 * unit;
    demand(dt <= tLimit && dn <= nLimit && dp <= pLimit,
           label + " |dt|,L2(dn),L2(dp)=" + std::to_string(dt) + "," + std::to_string(dn) +
           "," + std::to_string(dp) + " limits=" + std::to_string(tLimit) + "," +
           std::to_string(nLimit) + "," + std::to_string(pLimit));
    observed.add(dt, dn, dp);
}

NSDictionary* check_fixture(const Context& ctx, const Fixture& f, id<MTLComputePipelineState> echo,
                            id<MTLComputePipelineState> trace) {
    const auto packed = pack_scene(f.scene);
    const auto gpu = upload_scene(ctx, packed);
    check_echo(ctx, packed, gpu, echo);
    NSDictionary* saturation = @{};
    if (f.name == "analytic") {
        check_rejections(ctx, packed, gpu);
        // Every lane triggers a real nonfinite-input diagnostic in both traversal calls.
        const PtRay invalid{{std::numeric_limits<float>::quiet_NaN(),0,0,0},{0,0,-1,10}};
        const auto fault = dispatch_queries(ctx,gpu,std::vector<PtRay>(37,invalid),1,trace,
                                            {0,0,UINT32_MAX-1},{0,0,UINT32_MAX});
        saturation = @{@"initial":@(UINT32_MAX-1), @"error_events":@74,
                       @"expected":@(UINT32_MAX), @"actual":@(fault.counters[2])};
    }
    const auto geometry = unpack_primitives(packed);
    const Intersector originalBrute(f.scene.primitives, Accel::Brute), originalSah(f.scene.primitives, Accel::Sah);
    const Intersector packedBrute(geometry, Accel::Brute);
    std::vector<PtRay> rays;
    for (const auto& q : f.queries)
        rays.push_back({f4(q.ray.origin, q.nearT), f4(q.ray.direction, q.farT)});
    const auto brute = dispatch_queries(ctx, gpu, rays, 0, trace);
    const auto sah = dispatch_queries(ctx, gpu, rays, 1, trace);

    unsigned found = 0, changed = 0;
    MaxErrors originalError, packedError;
    NSMutableArray* named = [NSMutableArray array];
    for (size_t i=0; i<f.queries.size(); ++i) {
        const auto& q = f.queries[i];
        const std::string label = f.name + "/" + q.label;
        const auto original = reference(originalBrute, q.ray, q.nearT, q.farT);
        const auto cpuSah = reference(originalSah, q.ray, q.nearT, q.farT);
        demand(original.id()==cpuSah.id() && original.any==cpuSah.any &&
               (!original.closest || (original.h.t==cpuSah.h.t && original.h.frontFace==cpuSah.h.frontFace &&
                                       original.h.material==cpuSah.h.material &&
                                       length(original.h.normal-cpuSah.h.normal)==0)),
               label + " CPU brute/SAH disagreement");
        const Ray decoded{xyz(rays[i].origin), xyz(rays[i].direction)};
        const auto quant = reference(packedBrute, decoded, q.nearT, q.farT);
        if (q.originalId)
            demand(original.id()==*q.originalId && quant.id()==*q.packedId,
                   label + " analytic primitive original/packed expected " +
                   std::to_string(*q.originalId) + "/" + std::to_string(*q.packedId) + " actual " +
                   std::to_string(original.id()) + "/" + std::to_string(quant.id()));
        if (quant.closest) ++found;
        if (original.id()!=quant.id()) ++changed;
        for (const auto& mode : {std::pair{"brute",&brute},std::pair{"sah",&sah}}) {
            if (q.analyticT) {
                const double t = *q.analyticT;
                const double gpuT = mode.second->hits[i].normalT.w;
                demand(std::abs(original.h.t-t) < 1e-12 && (t == 1 ? gpuT == t : std::abs(gpuT-t) < 1e-6),
                       label + " disagrees with analytic chord");
            }
            check_hit(quant, mode.second->hits[i], packedError, label + "/packed/" + mode.first);
            if (f.name != "quantization")
                check_hit(original, mode.second->hits[i], originalError, label + "/original/" + mode.first);
        }
        if (f.name != "lab") {
            const auto& actual = sah.hits[i];
            [named addObject:@{@"case":ns(q.label), @"original_id":@(original.id()), @"packed_id":@(quant.id()),
                               @"gpu_brute_id":@(gpu_id(brute.hits[i])), @"gpu_sah_id":@(gpu_id(actual)),
                               @"original_t":original.closest ? (id)@(original.h.t) : [NSNull null],
                               @"packed_t":quant.closest ? (id)@(quant.h.t) : [NSNull null],
                               @"gpu_t":actual.meta.x != UINT32_MAX ? (id)@(actual.normalT.w) : [NSNull null],
                               @"gpu_front":@(actual.meta.z), @"gpu_material":@(actual.meta.y),
                               @"gpu_any":@(actual.meta.w)}];
        }
    }
    if (f.name == "lab") demand(found>40 && found<f.queries.size()-20, "Lab hit/miss coverage");
    return @{@"scene":ns(f.name), @"rays":@(rays.size()), @"packed_hits":@(found),
             @"quantized_classification_changes":@(changed), @"max_error_from_source":originalError.json(),
             @"max_error_from_packed":packedError.json(), @"checked_echo_uint32s":@220,
             @"invalid_index_stack_nonfinite_brute":@[@0,@0,@0],
             @"invalid_index_stack_nonfinite_sah":@[@0,@0,@0], @"saturation":saturation, @"named":named};
}
} // namespace

int geometry_checks(const pt::metal::Context& ctx) {
    NSMutableDictionary* report = [@{@"backend":@"metal", @"source_sha":@PT_SHA,
        @"configuration":@PT_CONFIG, @"operation":@"geometry_checks", @"device":ctx.device.name,
        @"registry_id":@(ctx.device.registryID), @"os":NSProcessInfo.processInfo.operatingSystemVersionString,
        @"library":ns(ctx.library_path), @"seed":@73401} mutableCopy];
    NSMutableArray* scenes = [NSMutableArray array];
    report[@"scenes"] = scenes;
    int status = 0;
    try {
        auto echo = pipeline(ctx, @"pt_scene_echo");
        auto trace = pipeline(ctx, @"pt_geometry_query");
        for (const auto& fixture : make_fixtures())
            [scenes addObject:check_fixture(ctx, fixture, echo, trace)];
        report[@"malformed_inputs_rejected"] = @[@"truncated primitive vector", @"out-of-range primitive index",
                                                 @"truncated Metal buffer"];
        report[@"ok"] = @YES;
    } catch (const std::exception& error) {
        report[@"ok"] = @NO;
        report[@"error"] = ns(error.what());
        status = 1;
    }
    NSError* error = nil;
    NSData* json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:&error];
    if (!json) throw std::runtime_error(error.localizedDescription.UTF8String ?: "geometry report JSON failed");
    std::fwrite(json.bytes, 1, json.length, stdout);
    std::putchar('\n');
    return status;
}
