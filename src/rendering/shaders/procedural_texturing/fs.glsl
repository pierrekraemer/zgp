
#define PI 3.141592653

// Environment
uniform vec4 u_ambiant_color;
uniform vec3 u_light_position;

// Camera
uniform mat4 u_view_matrix;
uniform vec2 u_minmax_energy;

// Texture options
uniform float u_scale_tex_coords;
uniform bool u_compensate_distorsions;
uniform float u_micro_priority;
uniform int u_blending_mode;
uniform bool u_override_param;

// Visualization options
uniform uint u_visu_option;
uniform uint u_visu_sample;
uniform bool u_visu_albedo_one_patch;
uniform bool u_normal_interpolated;

// Texture exemple
uniform sampler2D u_exemplar_texture;
uniform sampler2D u_exemplar_texture_priority;
uniform sampler2D u_exemplar_texture_normal;
uniform sampler2D u_exemplar_texture_roughness;

// Footprint options
uniform float u_footprint_scale;

struct Footprint
{
  vec2 uv;
  vec2 dx;
  vec2 dy;
};

// input
in vec3 frag_position;
in vec3 edge_ref;
in vec3 v_frag_position;
in float scaling_field;
in vec3 rotation_field;
in vec3 vertex_normal;

// output
out vec4 f_color;

// Texture Buffer Object
uniform usamplerBuffer u_info_triangles;
uniform samplerBuffer u_info_vertices;
uniform samplerBuffer u_vertices_normal;
uniform usamplerBuffer u_triangle_uvs;
uniform samplerBuffer u_corrected_uvs;
uniform samplerBuffer u_scaling_tile;
uniform samplerBuffer u_rotation_tile;
uniform samplerBuffer u_dir_ref_tile;
uniform samplerBuffer u_normal_samples;
uniform samplerBuffer u_samples_texture_position;
uniform usamplerBuffer u_face_index_buffer;

////////////////////////////////////// PBR Rendering //////////////////////////////////////

float DistributionGGX(vec3 N, vec3 H, float a)
{
  float a2 = a * a;
  float NdotH = max(dot(N, H), 0.0);
  float NdotH2 = NdotH * NdotH;

  float nom = a2;
  float denom = (NdotH2 * (a2 - 1.0) + 1.0);
  denom = PI * denom * denom;

  return nom / denom;
}

float GeometrySchlickGGX(float NdotV, float k)
{
  float nom = NdotV;
  float denom = NdotV * (1.0 - k) + k;

  return nom / denom;
}

float GeometrySmith(vec3 N, vec3 V, vec3 L, float k)
{
  float NdotV = max(dot(N, V), 0.0);
  float NdotL = max(dot(N, L), 0.0);
  float ggx1 = GeometrySchlickGGX(NdotV, k);
  float ggx2 = GeometrySchlickGGX(NdotL, k);

  return ggx1 * ggx2;
}

vec3 fresnelSchlick(float cosTheta, vec3 F0)
{
  return F0 + (1.0 - F0) * pow(1.0 - cosTheta, 5.0);
}

////////////////////////////////////// Mix Max /////////////////////////////////////////////
// Mix Max (Thank you Romimap <3)
struct gaussian_distribution {
  float mean;
  float variance;
};

// Rough but good enough approximation for the CDF of a centered and normalized Gaussian distribution
float CDF(float x) {
  return 0.5 + 0.5 * tanh(0.85 * x);
}

float PDF(float x) {
  return exp(-(x * x * 0.5)) / sqrt(2.0 * PI);
}

//See equation (13) in the paper.
float proba_a_over_b(gaussian_distribution A, gaussian_distribution B) {
  float w = max(sqrt(A.variance + B.variance), 0.0001);

  return 1.0 - CDF((A.mean - B.mean) / w);
}

//See equation (15) and (16) in the paper.
gaussian_distribution distribution_max_ab(gaussian_distribution A, gaussian_distribution B) {
  gaussian_distribution G;

  float w = max(sqrt(A.variance + B.variance), 0.001);
  G.mean = A.mean * CDF((A.mean - B.mean) / w)
      + B.mean * CDF((B.mean - A.mean) / w)
      + w * PDF((A.mean - B.mean) / w);

  G.variance = (A.variance + A.mean * A.mean) * CDF((A.mean - B.mean) / w)
      + (B.variance + B.mean * B.mean) * CDF((B.mean - A.mean) / w)
      + (A.mean + B.mean) * w * PDF((A.mean - B.mean) / w)
      - (G.mean * G.mean);
  return G;
}

struct mixmaxdata {
  vec3 color; // Mean value of the texture over the footprint
  gaussian_distribution priorities; // Gaussian distribution of the priorities over the footprint
  vec3 normal;
  float roughness;
};

mixmaxdata make_mixmaxdata(Footprint fp, sampler2D color, sampler2D priority, sampler2D normal, sampler2D roughness, float base) {
  float B = textureGrad(priority, fp.uv, fp.dx, fp.dy).r; //mean of the priorities
  float M = textureGrad(priority, fp.uv, fp.dx, fp.dy).g; //mean of the priorities squared (see LEAN-mapping)

  mixmaxdata m;
  m.color = textureGrad(color, fp.uv, fp.dx, fp.dy).rgb;
  m.normal = textureGrad(normal, fp.uv, fp.dx, fp.dy).rgb;
  m.roughness = textureGrad(roughness, fp.uv, fp.dx, fp.dy).r;
  m.priorities.mean = B;
  m.priorities.variance = M - B * B + base;
  return m;
}

void bias(inout mixmaxdata M, float v) {
  M.priorities.mean += v;
}

mixmaxdata compute_mixmax(mixmaxdata A, mixmaxdata B)
{
  mixmaxdata result;
  float t = proba_a_over_b(A.priorities, B.priorities);
  result.color = mix(A.color, B.color, t);
  result.normal = mix(A.normal, B.normal, t);
  result.roughness = mix(A.roughness, B.roughness, t);
  result.priorities = distribution_max_ab(A.priorities, B.priorities);
  return result;
}

mixmaxdata mixMax(Footprint fpA, Footprint fpB, Footprint fpC, vec3 bary, sampler2D albedo, sampler2D priority, sampler2D normal, sampler2D roughness, float micro_priority)
{
  mixmaxdata A = make_mixmaxdata(fpA, albedo, priority, normal, roughness, micro_priority);
  mixmaxdata B = make_mixmaxdata(fpB, albedo, priority, normal, roughness, micro_priority);
  mixmaxdata C = make_mixmaxdata(fpC, albedo, priority, normal, roughness, micro_priority);

  bias(A, bary.x);
  bias(B, bary.y);
  bias(C, bary.z);

  return compute_mixmax(compute_mixmax(A, B), C);
}

/////////////////////////////////////////// Utilities //////////////////////////////////////////////////

mat3 compute_TBN(vec3 N, vec3 v)
{
  vec3 T = normalize(cross(N, v));
  vec3 B = cross(N, T);
  return mat3(T, B, N);
}

vec2 getTexCoordFromVertexPlane(vec3 P, vec3 A, vec3 N, vec3 v)
{
  vec3 projPoint = P - dot(P - A, N) * N;

  mat3 TBN = compute_TBN(N, v);

  vec3 AP = projPoint - A;
  return vec2(dot(AP, TBN[0]), dot(AP, TBN[1]));
}

vec3 getBarycentric(vec3 P, vec3 A, vec3 B, vec3 C)
{
  vec3 v0 = B - A;
  vec3 v1 = C - A;
  vec3 v2 = P - A;

  float d00 = dot(v0, v0);
  float d01 = dot(v0, v1);
  float d11 = dot(v1, v1);
  float d20 = dot(v2, v0);
  float d21 = dot(v2, v1);

  float denom = d00 * d11 - d01 * d01;
  denom = max(denom, 1e-16);

  float v = (d11 * d20 - d01 * d21) / denom;
  float w = (d00 * d21 - d01 * d20) / denom;
  float u = 1.0 - v - w;

  return vec3(u, v, w);
}

mat2 rotate(float theta)
{
  return mat2(cos(theta), sin(theta), -sin(theta), cos(theta));
}

float pointInTriangleBary(vec3 P, vec3 A, vec3 B, vec3 C)
{
  vec3 bary = vec3(getBarycentric(P, A, B, C));
  float eps = 1e-6;

  if (bary.x >= -eps && bary.y >= -eps && bary.z >= -eps)
    return 1.0;
  return 0.0;
}

vec3 idColor(uint id)
{
  return fract(
    sin(vec3(id, id + 31u, id + 67u)) *
      43758.5453
  );
}

vec2 hash12(int n)
{
  float x = fract(sin(float(n) * 12.9898) * 43758.5453);
  float y = fract(sin(float(n) * 78.233) * 43758.5453);
  return vec2(x, y);
}

vec2 sampleTextureOffset(uint sample_id)
{
  vec2 texture_position = texelFetch(u_samples_texture_position, int(sample_id)).rg;
  return all(equal(texture_position, vec2(-1.0))) ? hash12(int(sample_id)) : texture_position;
}

// /////////////////////////////////////// Data parsing ////////////////////////////////////////
struct TriangleUVs
{
  uint samples[3];
  vec2 uvs[9];
  float distance_to_boundary[9];
};

TriangleUVs loadTriangleUVs(int id_face)
{
  TriangleUVs t;

  int base = id_face * 30;

  t.samples[0] = texelFetch(u_triangle_uvs, base + 0).r;
  t.samples[1] = texelFetch(u_triangle_uvs, base + 1).r;
  t.samples[2] = texelFetch(u_triangle_uvs, base + 2).r;

  int offset = base + 3;

  for (int i = 0; i < 3; ++i)
  {
    for (int j = 0; j < 3; ++j)
    {
      t.uvs[i * 3 + j].x = uintBitsToFloat(texelFetch(u_triangle_uvs, offset++).r);

      t.uvs[i * 3 + j].y = uintBitsToFloat(texelFetch(u_triangle_uvs, offset++).r);
    }
  }

  for (int i = 0; i < 3; ++i)
  {
    for (int j = 0; j < 3; ++j)
    {
      t.distance_to_boundary[i * 3 + j] = uintBitsToFloat(texelFetch(u_triangle_uvs, offset++).r);
    }
  }

  return t;
}

// Continuous UVs computed from the local face distortions.
vec2 loadCorrectedUV(int id_face, int p, vec3 bary)
{
  // Each face stores 3 patches x 3 corners; interpolate the selected patch's corner UVs at this fragment.
  int base = id_face * 9 + p * 3;
  vec2 uv0 = texelFetch(u_corrected_uvs, base + 0).xy;
  vec2 uv1 = texelFetch(u_corrected_uvs, base + 1).xy;
  vec2 uv2 = texelFetch(u_corrected_uvs, base + 2).xy;
  return bary.x * uv0 + bary.y * uv1 + bary.z * uv2;
}

//////////////////////////////////////////////// Main //////////////////////////////////////////////////////////////
void main() {


  vec3 N = normalize(cross(dFdx(v_frag_position), dFdy(v_frag_position)));
  if(u_normal_interpolated)
  {
    N = normalize((u_view_matrix * vec4(vertex_normal, 0.)).xyz);
  }
  vec3 L = normalize(-v_frag_position);
  float lambert_term = max(dot(N, L), 0.0);

  int id_primitive = gl_PrimitiveID;
  int id_face = int(texelFetch(u_face_index_buffer, id_primitive).r);
  ivec3 id_vertices = ivec3(texelFetch(u_info_triangles, id_primitive * 3).x, texelFetch(u_info_triangles, id_primitive * 3 + 1).x, texelFetch(u_info_triangles, id_primitive * 3 + 2).x);

  vec3 p1 = vec3(texelFetch(u_info_vertices, id_vertices.x * 3).x, texelFetch(u_info_vertices, id_vertices.x * 3 + 1).x, texelFetch(u_info_vertices, id_vertices.x * 3 + 2).x);
  vec3 p2 = vec3(texelFetch(u_info_vertices, id_vertices.y * 3).x, texelFetch(u_info_vertices, id_vertices.y * 3 + 1).x, texelFetch(u_info_vertices, id_vertices.y * 3 + 2).x);
  vec3 p3 = vec3(texelFetch(u_info_vertices, id_vertices.z * 3).x, texelFetch(u_info_vertices, id_vertices.z * 3 + 1).x, texelFetch(u_info_vertices, id_vertices.z * 3 + 2).x);

  vec3 n1 = vec3(texelFetch(u_vertices_normal, id_vertices.x * 3).x, texelFetch(u_vertices_normal, id_vertices.x * 3 + 1).x, texelFetch(u_vertices_normal, id_vertices.x * 3 + 2).x);
  vec3 n2 = vec3(texelFetch(u_vertices_normal, id_vertices.y * 3).x, texelFetch(u_vertices_normal, id_vertices.y * 3 + 1).x, texelFetch(u_vertices_normal, id_vertices.y * 3 + 2).x);
  vec3 n3 = vec3(texelFetch(u_vertices_normal, id_vertices.z * 3).x, texelFetch(u_vertices_normal, id_vertices.z * 3 + 1).x, texelFetch(u_vertices_normal, id_vertices.z * 3 + 2).x);

  vec3 bary = vec3(getBarycentric(frag_position, p1, p2, p3));

  vec2 u[3];
  float w[3];
  vec2 r[3];

  // We don't need uv buffer if we correct texture distorsions
  TriangleUVs triangleUVs = loadTriangleUVs(id_face);

  vec2 uv_sample[3];
  if (u_compensate_distorsions)
  {
    for (int i = 0; i < 3; i++)
    {
      uv_sample[i] = loadCorrectedUV(id_face, i, bary);
    }
  }
  else
  {
    for (int i = 0; i < 3; i++)
    {
      uv_sample[i] = bary.x * triangleUVs.uvs[i * 3 + 0] + bary.y * triangleUVs.uvs[i * 3 + 1] + bary.z * triangleUVs.uvs[i * 3 + 2];
    }
  }

  float distance_sample[3];
  distance_sample[0] = bary.x * triangleUVs.distance_to_boundary[0] + bary.y * triangleUVs.distance_to_boundary[1] + bary.z * triangleUVs.distance_to_boundary[2];
  distance_sample[1] = bary.x * triangleUVs.distance_to_boundary[3] + bary.y * triangleUVs.distance_to_boundary[4] + bary.z * triangleUVs.distance_to_boundary[5];
  distance_sample[2] = bary.x * triangleUVs.distance_to_boundary[6] + bary.y * triangleUVs.distance_to_boundary[7] + bary.z * triangleUVs.distance_to_boundary[8];

  float sum_distance = distance_sample[0] + distance_sample[1] + distance_sample[2];
  w[0] = distance_sample[0] / sum_distance;
  w[1] = distance_sample[1] / sum_distance;
  w[2] = distance_sample[2] / sum_distance;

  float scaling_per_sample[3];
  scaling_per_sample[0] = texelFetch(u_scaling_tile, int(triangleUVs.samples[0])).r;
  scaling_per_sample[1] = texelFetch(u_scaling_tile, int(triangleUVs.samples[1])).r;
  scaling_per_sample[2] = texelFetch(u_scaling_tile, int(triangleUVs.samples[2])).r;
  float fragment_scaling_value = u_scale_tex_coords + w[0] * scaling_per_sample[0] + w[1] * scaling_per_sample[1] + w[2] * scaling_per_sample[2];

  vec3 edge_ref_tile[3];
  edge_ref_tile[0] = texelFetch(u_dir_ref_tile, int(triangleUVs.samples[0])).rgb;
  edge_ref_tile[1] = texelFetch(u_dir_ref_tile, int(triangleUVs.samples[1])).rgb;
  edge_ref_tile[2] = texelFetch(u_dir_ref_tile, int(triangleUVs.samples[2])).rgb;

  vec3 rotation_per_sample[3];
  rotation_per_sample[0] = texelFetch(u_rotation_tile, int(triangleUVs.samples[0])).rgb;
  rotation_per_sample[1] = texelFetch(u_rotation_tile, int(triangleUVs.samples[1])).rgb;
  rotation_per_sample[2] = texelFetch(u_rotation_tile, int(triangleUVs.samples[2])).rgb;

  vec3 normal_per_sample[3];
  normal_per_sample[0] = texelFetch(u_normal_samples, int(triangleUVs.samples[0])).rgb;
  normal_per_sample[1] = texelFetch(u_normal_samples, int(triangleUVs.samples[1])).rgb;
  normal_per_sample[2] = texelFetch(u_normal_samples, int(triangleUVs.samples[2])).rgb;

  float angle_per_sample[3];
  angle_per_sample[0] = 0;
  angle_per_sample[1] = 0;
  angle_per_sample[2] = 0;

  vec3 interpolated_rotation = w[0] * rotation_per_sample[0] + w[1] * rotation_per_sample[1] + w[2] * rotation_per_sample[2];

  for (int i = 0; i < 3; i++)
  {
    if (length(interpolated_rotation) > 0.)
    {
      vec3 normal = normalize(normal_per_sample[i]);
      angle_per_sample[i] = atan(dot(normal, cross(edge_ref_tile[i], interpolated_rotation)), dot(edge_ref_tile[i], interpolated_rotation));
    }
  }

  for (int i = 0; i < 3; i++)
  {
    mat2 rotation_transform = inverse(rotate(angle_per_sample[i]));
    u[i] = rotation_transform * (uv_sample[i] * fragment_scaling_value);
  }

  r[0] = sampleTextureOffset(triangleUVs.samples[0]);
  r[1] = sampleTextureOffset(triangleUVs.samples[1]);
  r[2] = sampleTextureOffset(triangleUVs.samples[2]);

  Footprint fp[3];
  fp[0].uv = u[0] + r[0];
  fp[1].uv = u[1] + r[1];
  fp[2].uv = u[2] + r[2];

  for(int i = 0; i < 3; i++)
  {
    fp[i].dx = dFdx(fp[i].uv) * exp2(u_footprint_scale-1);
    fp[i].dy = dFdy(fp[i].uv) * exp2(u_footprint_scale-1);
  }

  vec3 c[3];
  c[0] = textureGrad(u_exemplar_texture, fp[0].uv, fp[0].dx, fp[0].dy).xyz;
  c[1] = textureGrad(u_exemplar_texture, fp[1].uv, fp[1].dx, fp[1].dy).xyz;
  c[2] = textureGrad(u_exemplar_texture, fp[2].uv, fp[2].dx, fp[2].dy).xyz;

  vec3 albedo;

  if (!u_visu_albedo_one_patch)
    albedo = vec3(c[0] * w[0] + c[1] * w[1] + c[2] * w[2]);

  else
    albedo = c[u_visu_sample];

  //TODO fix perf with high texture scaling
  vec4 result;
  if (u_blending_mode == 1)
  {
    mixmaxdata M;
    M = mixMax(fp[0], fp[1], fp[2], vec3(w[0], w[1], w[2]), u_exemplar_texture, u_exemplar_texture_priority, u_exemplar_texture_normal, u_exemplar_texture_roughness, u_micro_priority);

    // Normal mapping
    vec3 normal = normalize(M.normal * 2. - 1.);
    vec3 view_edge_ref = (u_view_matrix * vec4(edge_ref, 0.)).rgb;
    mat3 TBN = compute_TBN(N, view_edge_ref);
    vec3 mixmax_albedo = M.color;
    vec3 mixmax_normal = normalize(TBN * normal);
    float roughness = M.roughness;

    // We work in camera space
    vec3 lightColor = vec3(1.);
    vec3 P = v_frag_position;
    vec3 V = normalize(-P);
    vec3 H = normalize(V + L);
    float NdotV = max(dot(mixmax_normal, V), 0.0);
    float NdotL = max(dot(mixmax_normal, L), 0.0);

    // Micro-facets distribution
    float a = max(roughness, 0.045);
    a = a * a;
    float D = DistributionGGX(mixmax_normal, H, a);

    // Self shadowing approximation
    float k = (roughness + 1.0);
    k = (k * k) / 8.0;

    float G = GeometrySmith(mixmax_normal, V, L, k);
    vec3 F = fresnelSchlick(max(dot(H, V), 0.0), vec3(0.04));

    // Specular reflection Cook-Torrance
    vec3 numerator = D * G * F;
    float denominator = max(4.0 * NdotV * NdotL, 0.001);
    vec3 specular = numerator / denominator;

    vec3 kS = F;
    vec3 kD = vec3(1.0) - kS;

    vec3 diffuse = kD * mixmax_albedo / PI;

    vec3 Lo = (diffuse + specular) * lightColor * NdotL * 2.5;
    // TODO replace by cube map
    vec3 ambiant = u_ambiant_color.rgb;

    result = vec4(ambiant + Lo, 1.);
    // vec3 normalWS = normalize(TBN * normal);
    // result = vec4(M.color * dot(normalWS, L), 1);
  }
  else
  {
    result = vec4(albedo * lambert_term, 1.);
  }

  switch (u_visu_option)
  {
    // TnB
    case 0:
    f_color = result;
    break;
    // Sample ID
    case 1:
    f_color = vec4(idColor(triangleUVs.samples[u_visu_sample]), 1);
    break;
    // UV
    case 2:
    f_color = vec4(fp[u_visu_sample].uv, 0, 1);
    break;
    // Distance from border
    case 3:
    f_color = vec4(w[u_visu_sample], 0, 0, 1);
    break;
    // Tile reference direction
    case 4:
    f_color = vec4(edge_ref_tile[u_visu_sample], 1);
    break;
    // Tile scaling value
    case 5:
    f_color = vec4(scaling_per_sample[u_visu_sample], 0, 0, 1);
    break;
    // Tile rotation angle
    case 6:
    // f_color = vec4(rotation_value_a[u_visu_sample] / (2. * PI), 0, 0, 1);
    f_color = vec4(angle_per_sample[u_visu_sample] / (2. * PI), 0, 0, 1);
    break;
    // Sample Normal
    case 7:
    f_color = vec4(normal_per_sample[u_visu_sample], 1);
    break;
    // Fragment scaling value
    case 8:
    f_color = vec4(fragment_scaling_value);
    break;
    // Fragment normalized rotation angle
    case 9:
    f_color = vec4(interpolated_rotation, 1);
    break;
  }
}
