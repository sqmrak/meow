// dual kawase blur: mode 0 halves the picture, mode 1 doubles it, mode 2 doubles it and lifts the color
uniform sampler2D u_tex;
uniform sampler2D u_original;
uniform float u_opacity;
uniform vec2 u_texel;
uniform float u_offset;
uniform int u_mode;
in vec2 v_uv;
out vec4 o_color;

void main() {
    vec2 d = u_texel * u_offset;
    vec3 c;
    if (u_mode == 0) {
        c = texture(u_tex, v_uv).rgb * 4.0;
        c += texture(u_tex, v_uv + vec2(-d.x, -d.y)).rgb;
        c += texture(u_tex, v_uv + vec2(d.x, -d.y)).rgb;
        c += texture(u_tex, v_uv + vec2(-d.x, d.y)).rgb;
        c += texture(u_tex, v_uv + vec2(d.x, d.y)).rgb;
        c /= 8.0;
    } else {
        c = texture(u_tex, v_uv + vec2(-2.0 * d.x, 0.0)).rgb;
        c += texture(u_tex, v_uv + vec2(2.0 * d.x, 0.0)).rgb;
        c += texture(u_tex, v_uv + vec2(0.0, -2.0 * d.y)).rgb;
        c += texture(u_tex, v_uv + vec2(0.0, 2.0 * d.y)).rgb;
        c += texture(u_tex, v_uv + vec2(-d.x, d.y)).rgb * 2.0;
        c += texture(u_tex, v_uv + vec2(d.x, d.y)).rgb * 2.0;
        c += texture(u_tex, v_uv + vec2(-d.x, -d.y)).rgb * 2.0;
        c += texture(u_tex, v_uv + vec2(d.x, -d.y)).rgb * 2.0;
        c /= 12.0;
    }
    if (u_mode == 2) {
        float l = dot(c, vec3(0.2126, 0.7152, 0.0722));
        c = clamp(mix(vec3(l), c, 1.15), 0.0, 1.0);
        c = mix(texture(u_original, v_uv).rgb, c, u_opacity);
    }
    o_color = vec4(c, 1.0);
}
