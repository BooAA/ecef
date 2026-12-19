/* SPDX-License-Identifier: GPL-3.0-or-later */
#define _POSIX_C_SOURCE 200809L

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <linux/dma-buf.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#if __has_include(<drm/drm_fourcc.h>)
#include <drm/drm_fourcc.h>
#else
#include <libdrm/drm_fourcc.h>
#endif

#include <va/va.h>
#include <va/va_drm.h>
#include <va/va_drmcommon.h>
#include <va/va_vpp.h>

enum {
	PROBE_W = 320,
	PROBE_H = 240,
};

static int filter_render_node(const struct dirent *ent)
{
	return strncmp(ent->d_name, "renderD", 7) == 0;
}

static int open_render_node(char *path_out, size_t path_cap)
{
	const char *env = getenv("ECEF_RENDER_NODE");
	if (env && env[0] != '\0') {
		int fd = open(env, O_RDWR | O_CLOEXEC);
		if (fd < 0) {
			fprintf(stderr, "open(%s): %s\n", env, strerror(errno));
			return -1;
		}
		snprintf(path_out, path_cap, "%s", env);
		return fd;
	}

	const char *def = "/dev/dri/renderD128";
	int fd = open(def, O_RDWR | O_CLOEXEC);
	if (fd >= 0) {
		snprintf(path_out, path_cap, "%s", def);
		return fd;
	}

	struct dirent **list = NULL;
	int n = scandir("/dev/dri", &list, filter_render_node, alphasort);
	if (n < 0) {
		fprintf(stderr, "scandir(/dev/dri): %s\n", strerror(errno));
		return -1;
	}

	int found_fd = -1;
	for (int i = 0; i < n; i++) {
		char cand[300];
		snprintf(cand, sizeof(cand), "/dev/dri/%s", list[i]->d_name);
		if (found_fd < 0) {
			fd = open(cand, O_RDWR | O_CLOEXEC);
			if (fd >= 0) {
				found_fd = fd;
				snprintf(path_out, path_cap, "%s", cand);
			}
		}
		free(list[i]);
	}
	free(list);

	if (found_fd < 0)
		fprintf(stderr, "no openable /dev/dri/renderD* node found\n");
	return found_fd;
}

static const char *va_status_short(VAStatus st)
{
	static char buf[24];
	switch (st) {
	case VA_STATUS_SUCCESS:
		return "OK";
	case VA_STATUS_ERROR_OPERATION_FAILED:
		return "OP_FAIL";
	case VA_STATUS_ERROR_UNIMPLEMENTED:
		return "UNIMPL";
	case VA_STATUS_ERROR_INVALID_DISPLAY:
		return "INV_DPY";
	case VA_STATUS_ERROR_INVALID_CONFIG:
		return "INV_CFG";
	case VA_STATUS_ERROR_INVALID_CONTEXT:
		return "INV_CTX";
	case VA_STATUS_ERROR_INVALID_SURFACE:
		return "INV_SURF";
	case VA_STATUS_ERROR_INVALID_BUFFER:
		return "INV_BUF";
	case VA_STATUS_ERROR_INVALID_IMAGE:
		return "INV_IMG";
	case VA_STATUS_ERROR_INVALID_VALUE:
		return "INV_VAL";
	case VA_STATUS_ERROR_INVALID_PARAMETER:
		return "INV_PARAM";
	case VA_STATUS_ERROR_ALLOCATION_FAILED:
		return "ALLOC_FAIL";
	case VA_STATUS_ERROR_UNSUPPORTED_PROFILE:
		return "UNSUP_PROF";
	case VA_STATUS_ERROR_UNSUPPORTED_ENTRYPOINT:
		return "UNSUP_EP";
	case VA_STATUS_ERROR_UNSUPPORTED_RT_FORMAT:
		return "UNSUP_FMT";
	case VA_STATUS_ERROR_UNSUPPORTED_MEMORY_TYPE:
		return "UNSUP_MEM";
	case VA_STATUS_ERROR_ATTR_NOT_SUPPORTED:
		return "UNSUP_ATTR";
	default:
		snprintf(buf, sizeof(buf), "ERR(0x%x)", (unsigned)st);
		return buf;
	}
}

static const char *attrib_type_name(VASurfaceAttribType t)
{
	switch (t) {
	case VASurfaceAttribNone:
		return "None";
	case VASurfaceAttribPixelFormat:
		return "PixelFormat";
	case VASurfaceAttribMinWidth:
		return "MinWidth";
	case VASurfaceAttribMaxWidth:
		return "MaxWidth";
	case VASurfaceAttribMinHeight:
		return "MinHeight";
	case VASurfaceAttribMaxHeight:
		return "MaxHeight";
	case VASurfaceAttribMemoryType:
		return "MemoryType";
	case VASurfaceAttribExternalBufferDescriptor:
		return "ExtBufDesc";
	case VASurfaceAttribUsageHint:
		return "UsageHint";
	case VASurfaceAttribDRMFormatModifiers:
		return "DRMFormatModifiers";
	case VASurfaceAttribAlignmentSize:
		return "AlignmentSize";
	default:
		return "Unknown";
	}
}

static void fourcc_to_str(uint32_t fourcc, char out[5])
{
	for (int i = 0; i < 4; i++) {
		unsigned char c = (unsigned char)((fourcc >> (i * 8)) & 0xffU);
		out[i] = (c >= 0x20 && c <= 0x7e) ? (char)c : '?';
	}
	out[4] = '\0';
}

static const char *amd_tile_ver_name(uint32_t ver)
{
	switch (ver) {
	case 0:
		return "GFX6";
	case 1:
		return "GFX9";
	case 2:
		return "GFX10";
	case 3:
		return "GFX10_RBPLUS";
	case 4:
		return "GFX11";
	case 5:
		return "GFX12";
	default:
		return "GFX?";
	}
}

static void format_modifier(uint64_t mod, char *buf, size_t cap)
{
	if (mod == DRM_FORMAT_MOD_LINEAR) {
		snprintf(buf, cap, "LINEAR (0x0)");
		return;
	}
	if (mod == DRM_FORMAT_MOD_INVALID) {
		snprintf(buf, cap, "INVALID (0x%" PRIx64 ")", mod);
		return;
	}
	switch (mod) {
	case I915_FORMAT_MOD_X_TILED:
		snprintf(buf, cap, "INTEL_X_TILED (0x%" PRIx64 ")", mod);
		return;
	case I915_FORMAT_MOD_Y_TILED:
		snprintf(buf, cap, "INTEL_Y_TILED (0x%" PRIx64 ")", mod);
		return;
	case I915_FORMAT_MOD_Yf_TILED:
		snprintf(buf, cap, "INTEL_Yf_TILED (0x%" PRIx64 ")", mod);
		return;
	case I915_FORMAT_MOD_Y_TILED_CCS:
		snprintf(buf, cap, "INTEL_Y_TILED_CCS (0x%" PRIx64 ")", mod);
		return;
	case I915_FORMAT_MOD_Yf_TILED_CCS:
		snprintf(buf, cap, "INTEL_Yf_TILED_CCS (0x%" PRIx64 ")", mod);
		return;
	case I915_FORMAT_MOD_Y_TILED_GEN12_RC_CCS:
		snprintf(buf, cap, "INTEL_Y_GEN12_RC_CCS (0x%" PRIx64 ")", mod);
		return;
	case I915_FORMAT_MOD_Y_TILED_GEN12_MC_CCS:
		snprintf(buf, cap, "INTEL_Y_GEN12_MC_CCS (0x%" PRIx64 ")", mod);
		return;
	case I915_FORMAT_MOD_Y_TILED_GEN12_RC_CCS_CC:
		snprintf(buf, cap, "INTEL_Y_GEN12_RC_CCS_CC (0x%" PRIx64 ")", mod);
		return;
	case I915_FORMAT_MOD_4_TILED:
		snprintf(buf, cap, "INTEL_4_TILED (0x%" PRIx64 ")", mod);
		return;
#ifdef I915_FORMAT_MOD_4_TILED_DG2_RC_CCS
	case I915_FORMAT_MOD_4_TILED_DG2_RC_CCS:
		snprintf(buf, cap, "INTEL_4_DG2_RC_CCS (0x%" PRIx64 ")", mod);
		return;
#endif
#ifdef I915_FORMAT_MOD_4_TILED_MTL_RC_CCS
	case I915_FORMAT_MOD_4_TILED_MTL_RC_CCS:
		snprintf(buf, cap, "INTEL_4_MTL_RC_CCS (0x%" PRIx64 ")", mod);
		return;
#endif
	default:
		break;
	}

	uint32_t vendor = (uint32_t)(mod >> 56);
	if (vendor == DRM_FORMAT_MOD_VENDOR_AMD) {
		uint32_t tile_ver = (uint32_t)(mod & 0xffU);
		uint32_t tile = (uint32_t)((mod >> 8) & 0x1fU);
		uint32_t dcc = (uint32_t)((mod >> 13) & 0x1U);
		snprintf(buf, cap, "AMD_%s_T%u%s (0x%" PRIx64 ")",
			 amd_tile_ver_name(tile_ver), tile, dcc ? "_DCC" : "", mod);
		return;
	}

	snprintf(buf, cap, "V0x%02x (0x%" PRIx64 ")", vendor, mod);
}

static void close_exported_fds(VADRMPRIMESurfaceDescriptor *desc)
{
	for (uint32_t i = 0; i < desc->num_objects && i < 4; i++) {
		if (desc->objects[i].fd >= 0) {
			close(desc->objects[i].fd);
			desc->objects[i].fd = -1;
		}
	}
}

static void print_vpp_surface_attribs(VADisplay dpy, VAConfigID vpp_cfg)
{
	if (vpp_cfg == VA_INVALID_ID) {
		printf("vpp_attribs: skipped (no VAProfileNone/VideoProc config)\n");
		return;
	}

	unsigned int count = 0;
	VAStatus st = vaQuerySurfaceAttributes(dpy, vpp_cfg, NULL, &count);
	if (st != VA_STATUS_SUCCESS || count == 0) {
		printf("vpp_attribs: vaQuerySurfaceAttributes failed (%s, n=%u)\n",
		       va_status_short(st), count);
		return;
	}

	VASurfaceAttrib *attrs = calloc(count, sizeof(*attrs));
	if (!attrs)
		return;

	st = vaQuerySurfaceAttributes(dpy, vpp_cfg, attrs, &count);
	if (st != VA_STATUS_SUCCESS) {
		printf("vpp_attribs: vaQuerySurfaceAttributes failed (%s)\n",
		       va_status_short(st));
		free(attrs);
		return;
	}

	unsigned int seen_flags[VASurfaceAttribCount];
	memset(seen_flags, 0, sizeof(seen_flags));
	int seen[VASurfaceAttribCount];
	memset(seen, 0, sizeof(seen));

	printf("vpp_formats:");
	int fmt_printed = 0;
	for (unsigned int i = 0; i < count; i++) {
		VASurfaceAttribType t = attrs[i].type;
		if ((int)t >= 0 && t < VASurfaceAttribCount) {
			seen[t] = 1;
			seen_flags[t] |= attrs[i].flags;
		}
		if (t == VASurfaceAttribPixelFormat &&
		    attrs[i].value.type == VAGenericValueTypeInteger) {
			char fc[5];
			fourcc_to_str((uint32_t)attrs[i].value.value.i, fc);
			printf("%s%s", fmt_printed ? "," : " ", fc);
			fmt_printed++;
		}
	}
	if (!fmt_printed)
		printf(" (none)");
	printf("\n");

	printf("vpp_attribs:");
	int attr_printed = 0;
	for (int t = 0; t < VASurfaceAttribCount; t++) {
		if (!seen[t])
			continue;
		printf("%s%s", attr_printed ? "," : " ", attrib_type_name((VASurfaceAttribType)t));
		attr_printed++;
	}
	printf(" | DRMFormatModifiers=%s",
	       seen[VASurfaceAttribDRMFormatModifiers] ? "ADVERTISED" : "NOT_ADVERTISED");
	if (seen[VASurfaceAttribDRMFormatModifiers]) {
		printf("(flags=0x%x)", seen_flags[VASurfaceAttribDRMFormatModifiers]);
	}
	printf("\n");

	free(attrs);
}

static void run_surface_matrix(VADisplay dpy)
{
	struct fmt_case {
		const char *name;
		unsigned int rt_format;
		uint32_t fourcc;
	} fmts[] = {
		{ "BGRA", VA_RT_FORMAT_RGB32, VA_FOURCC_BGRA },
		{ "ARGB", VA_RT_FORMAT_RGB32, VA_FOURCC_ARGB },
		{ "NV12", VA_RT_FORMAT_YUV420, VA_FOURCC_NV12 },
	};

	struct hint_case {
		const char *name;
		int32_t value;
	} hints[] = {
		{ "GENERIC", VA_SURFACE_ATTRIB_USAGE_HINT_GENERIC },
		{ "VPP_WRITE", VA_SURFACE_ATTRIB_USAGE_HINT_VPP_WRITE },
		{ "GENERIC|VPP_WRITE",
		  VA_SURFACE_ATTRIB_USAGE_HINT_GENERIC | VA_SURFACE_ATTRIB_USAGE_HINT_VPP_WRITE },
		{ "DECODER", VA_SURFACE_ATTRIB_USAGE_HINT_DECODER },
	};

	printf("%-6s | %-17s | %-8s | %-6s | %-10s | %-10s | %s\n",
	       "format", "hints", "lin_attr", "prime2", "create", "export", "modifier");
	printf("-------+-------------------+----------+--------+------------+------------+----------------------------------\n");

	for (size_t fi = 0; fi < sizeof(fmts) / sizeof(fmts[0]); fi++) {
		for (size_t hi = 0; hi < sizeof(hints) / sizeof(hints[0]); hi++) {
			for (int lin = 0; lin <= 1; lin++) {
				for (int p2 = 0; p2 <= 1; p2++) {
					uint64_t mod_linear = DRM_FORMAT_MOD_LINEAR;
					VADRMFormatModifierList mod_list = {
						.num_modifiers = 1,
						.modifiers = &mod_linear,
					};

					VASurfaceAttrib attrs[4];
					unsigned int na = 0;

					attrs[na++] = (VASurfaceAttrib){
						.type = VASurfaceAttribPixelFormat,
						.flags = VA_SURFACE_ATTRIB_SETTABLE,
						.value.type = VAGenericValueTypeInteger,
						.value.value.i = (int32_t)fmts[fi].fourcc,
					};
					attrs[na++] = (VASurfaceAttrib){
						.type = VASurfaceAttribUsageHint,
						.flags = VA_SURFACE_ATTRIB_SETTABLE,
						.value.type = VAGenericValueTypeInteger,
						.value.value.i = hints[hi].value,
					};
					if (lin) {
						attrs[na++] = (VASurfaceAttrib){
							.type = VASurfaceAttribDRMFormatModifiers,
							.flags = VA_SURFACE_ATTRIB_SETTABLE,
							.value.type = VAGenericValueTypePointer,
							.value.value.p = &mod_list,
						};
					}
					if (p2) {
						attrs[na++] = (VASurfaceAttrib){
							.type = VASurfaceAttribMemoryType,
							.flags = VA_SURFACE_ATTRIB_SETTABLE,
							.value.type = VAGenericValueTypeInteger,
							.value.value.i = (int32_t)VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2,
						};
					}

					VASurfaceID surf = VA_INVALID_SURFACE;
					VAStatus st_c = vaCreateSurfaces(
						dpy, fmts[fi].rt_format, PROBE_W, PROBE_H,
						&surf, 1, attrs, na);

					VAStatus st_e = VA_STATUS_SUCCESS;
					char mod_str[64] = "-";

					if (st_c == VA_STATUS_SUCCESS) {
						VADRMPRIMESurfaceDescriptor desc;
						memset(&desc, 0, sizeof(desc));
						for (int k = 0; k < 4; k++)
							desc.objects[k].fd = -1;

						st_e = vaExportSurfaceHandle(
							dpy, surf,
							VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2,
							VA_EXPORT_SURFACE_READ_ONLY |
								VA_EXPORT_SURFACE_COMPOSED_LAYERS,
							&desc);
						if (st_e == VA_STATUS_SUCCESS && desc.num_objects > 0) {
							format_modifier(desc.objects[0].drm_format_modifier,
									mod_str, sizeof(mod_str));
						}
						close_exported_fds(&desc);
						vaDestroySurfaces(dpy, &surf, 1);
					}

					printf("%-6s | %-17s | %-8s | %-6s | %-10s | %-10s | %s\n",
					       fmts[fi].name,
					       hints[hi].name,
					       lin ? "yes" : "no",
					       p2 ? "yes" : "no",
					       va_status_short(st_c),
					       st_c == VA_STATUS_SUCCESS ? va_status_short(st_e) : "-",
					       mod_str);
				}
			}
		}
	}
}

static int fill_nv12_solid_red(VADisplay dpy, VASurfaceID surf, uint32_t w, uint32_t h)
{
	VAImage img;
	memset(&img, 0, sizeof(img));
	int used_put_image = 0;

	VAStatus st = vaDeriveImage(dpy, surf, &img);
	if (st != VA_STATUS_SUCCESS || img.format.fourcc != VA_FOURCC_NV12 || img.num_planes < 2) {
		if (st == VA_STATUS_SUCCESS)
			vaDestroyImage(dpy, img.image_id);

		VAImageFormat nv12_fmt = {
			.fourcc = VA_FOURCC_NV12,
			.byte_order = VA_LSB_FIRST,
			.bits_per_pixel = 12,
		};
		int max_fmts = vaMaxNumImageFormats(dpy);
		if (max_fmts > 0) {
			VAImageFormat *fmts = calloc((size_t)max_fmts, sizeof(*fmts));
			int nfmt = 0;
			if (fmts && vaQueryImageFormats(dpy, fmts, &nfmt) == VA_STATUS_SUCCESS) {
				for (int i = 0; i < nfmt; i++) {
					if (fmts[i].fourcc == VA_FOURCC_NV12) {
						nv12_fmt = fmts[i];
						break;
					}
				}
			}
			free(fmts);
		}

		memset(&img, 0, sizeof(img));
		st = vaCreateImage(dpy, &nv12_fmt, (int)w, (int)h, &img);
		if (st != VA_STATUS_SUCCESS) {
			fprintf(stderr, "vaCreateImage(NV12): %s\n", va_status_short(st));
			return -1;
		}
		used_put_image = 1;
	}

	void *ptr = NULL;
	st = vaMapBuffer(dpy, img.buf, &ptr);
	if (st != VA_STATUS_SUCCESS || !ptr) {
		fprintf(stderr, "vaMapBuffer(NV12): %s\n", va_status_short(st));
		vaDestroyImage(dpy, img.image_id);
		return -1;
	}

	uint8_t *base = (uint8_t *)ptr;
	for (uint32_t y = 0; y < h; y++)
		memset(base + img.offsets[0] + y * img.pitches[0], 81, w);

	for (uint32_t y = 0; y < h / 2; y++) {
		uint8_t *uv = base + img.offsets[1] + y * img.pitches[1];
		for (uint32_t x = 0; x < w; x += 2) {
			uv[x + 0] = 90;
			uv[x + 1] = 240;
		}
	}

	vaUnmapBuffer(dpy, img.buf);

	if (used_put_image) {
		st = vaPutImage(dpy, surf, img.image_id, 0, 0, w, h, 0, 0, w, h);
		if (st != VA_STATUS_SUCCESS) {
			fprintf(stderr, "vaPutImage(NV12): %s\n", va_status_short(st));
			vaDestroyImage(dpy, img.image_id);
			return -1;
		}
	}

	vaDestroyImage(dpy, img.image_id);
	return 0;
}

static int dmabuf_sync(int fd, uint64_t flags)
{
	struct dma_buf_sync sync = { .flags = flags };
	int rc;
	do {
		rc = ioctl(fd, DMA_BUF_IOCTL_SYNC, &sync);
	} while (rc < 0 && (errno == EINTR || errno == EAGAIN));
	return rc;
}

static VASurfaceID create_vpp_dst_surface(VADisplay dpy, uint32_t w, uint32_t h,
					  int *is_linear_req, const char **hint_used)
{
	uint64_t mod_linear = DRM_FORMAT_MOD_LINEAR;
	VADRMFormatModifierList mod_list = {
		.num_modifiers = 1,
		.modifiers = &mod_linear,
	};
	/* Try GENERIC first to match ecef's implicit-layout X11 import path. */
	const struct {
		const char *name;
		int32_t value;
	} hints[2] = {
		{ "GENERIC", VA_SURFACE_ATTRIB_USAGE_HINT_GENERIC },
		{ "VPP_WRITE", VA_SURFACE_ATTRIB_USAGE_HINT_VPP_WRITE },
	};

	for (int hi = 0; hi < 2; hi++) {
		for (int try_lin = 1; try_lin >= 0; try_lin--) {
			VASurfaceAttrib attrs[3];
			unsigned int na = 0;
			attrs[na++] = (VASurfaceAttrib){
				.type = VASurfaceAttribPixelFormat,
				.flags = VA_SURFACE_ATTRIB_SETTABLE,
				.value.type = VAGenericValueTypeInteger,
				.value.value.i = (int32_t)VA_FOURCC_BGRA,
			};
			attrs[na++] = (VASurfaceAttrib){
				.type = VASurfaceAttribUsageHint,
				.flags = VA_SURFACE_ATTRIB_SETTABLE,
				.value.type = VAGenericValueTypeInteger,
				.value.value.i = hints[hi].value,
			};
			if (try_lin) {
				attrs[na++] = (VASurfaceAttrib){
					.type = VASurfaceAttribDRMFormatModifiers,
					.flags = VA_SURFACE_ATTRIB_SETTABLE,
					.value.type = VAGenericValueTypePointer,
					.value.value.p = &mod_list,
				};
			}
			VASurfaceID surf = VA_INVALID_SURFACE;
			if (vaCreateSurfaces(dpy, VA_RT_FORMAT_RGB32, w, h, &surf, 1, attrs, na) ==
			    VA_STATUS_SUCCESS) {
				*is_linear_req = try_lin;
				*hint_used = hints[hi].name;
				return surf;
			}
		}
	}
	return VA_INVALID_SURFACE;
}

static int run_vpp_blit(VADisplay dpy, VAConfigID vpp_cfg)
{
	if (vpp_cfg == VA_INVALID_ID) {
		printf("VPP blit NV12->RGB32: FAIL (no VideoProc config)\n");
		return 1;
	}

	VASurfaceID src = VA_INVALID_SURFACE;
	VASurfaceAttrib src_attrs[2] = {
		{
			.type = VASurfaceAttribPixelFormat,
			.flags = VA_SURFACE_ATTRIB_SETTABLE,
			.value.type = VAGenericValueTypeInteger,
			.value.value.i = (int32_t)VA_FOURCC_NV12,
		},
		{
			.type = VASurfaceAttribUsageHint,
			.flags = VA_SURFACE_ATTRIB_SETTABLE,
			.value.type = VAGenericValueTypeInteger,
			.value.value.i = VA_SURFACE_ATTRIB_USAGE_HINT_GENERIC,
		},
	};
	VAStatus st = vaCreateSurfaces(dpy, VA_RT_FORMAT_YUV420, PROBE_W, PROBE_H,
				       &src, 1, src_attrs, 2);
	if (st != VA_STATUS_SUCCESS) {
		printf("VPP blit NV12->RGB32: FAIL (create src: %s)\n", va_status_short(st));
		return 1;
	}

	int lin_req = 0;
	const char *hint_used = "GENERIC";
	VASurfaceID dst = create_vpp_dst_surface(dpy, PROBE_W, PROBE_H, &lin_req, &hint_used);
	if (dst == VA_INVALID_SURFACE) {
		printf("VPP blit NV12->RGB32: FAIL (create dst)\n");
		vaDestroySurfaces(dpy, &src, 1);
		return 1;
	}

	if (fill_nv12_solid_red(dpy, src, PROBE_W, PROBE_H) != 0) {
		printf("VPP blit NV12->RGB32: FAIL (fill NV12)\n");
		vaDestroySurfaces(dpy, &dst, 1);
		vaDestroySurfaces(dpy, &src, 1);
		return 1;
	}

	VAContextID ctx = VA_INVALID_ID;
	st = vaCreateContext(dpy, vpp_cfg, PROBE_W, PROBE_H, VA_PROGRESSIVE, &dst, 1, &ctx);
	if (st != VA_STATUS_SUCCESS) {
		printf("VPP blit NV12->RGB32: FAIL (vaCreateContext: %s)\n", va_status_short(st));
		vaDestroySurfaces(dpy, &dst, 1);
		vaDestroySurfaces(dpy, &src, 1);
		return 1;
	}

	VARectangle src_rect = { 0, 0, PROBE_W, PROBE_H };
	VARectangle dst_rect = { 0, 0, PROBE_W, PROBE_H };
	VAProcPipelineParameterBuffer param;
	memset(&param, 0, sizeof(param));
	param.surface = src;
	param.surface_region = &src_rect;
	param.surface_color_standard = VAProcColorStandardBT601;
	param.output_region = &dst_rect;
	param.output_color_standard = VAProcColorStandardSRGB;

	VABufferID buf_id = VA_INVALID_ID;
	st = vaCreateBuffer(dpy, ctx, VAProcPipelineParameterBufferType,
			    sizeof(param), 1, &param, &buf_id);
	if (st == VA_STATUS_SUCCESS)
		st = vaBeginPicture(dpy, ctx, dst);
	if (st == VA_STATUS_SUCCESS)
		st = vaRenderPicture(dpy, ctx, &buf_id, 1);
	if (st == VA_STATUS_SUCCESS)
		st = vaEndPicture(dpy, ctx);
	if (st == VA_STATUS_SUCCESS)
		st = vaSyncSurface(dpy, dst);
	if (buf_id != VA_INVALID_ID)
		vaDestroyBuffer(dpy, buf_id);

	if (st != VA_STATUS_SUCCESS) {
		printf("VPP blit NV12->RGB32: FAIL (VPP render/sync: %s)\n", va_status_short(st));
		vaDestroyContext(dpy, ctx);
		vaDestroySurfaces(dpy, &dst, 1);
		vaDestroySurfaces(dpy, &src, 1);
		return 1;
	}

	VADRMPRIMESurfaceDescriptor desc;
	memset(&desc, 0, sizeof(desc));
	for (int i = 0; i < 4; i++)
		desc.objects[i].fd = -1;

	st = vaExportSurfaceHandle(
		dpy, dst, VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2,
		VA_EXPORT_SURFACE_READ_ONLY | VA_EXPORT_SURFACE_COMPOSED_LAYERS, &desc);
	if (st != VA_STATUS_SUCCESS || desc.num_objects == 0 || desc.num_layers == 0 ||
	    desc.layers[0].num_planes == 0) {
		printf("VPP blit NV12->RGB32: FAIL (export: %s)\n", va_status_short(st));
		close_exported_fds(&desc);
		vaDestroyContext(dpy, ctx);
		vaDestroySurfaces(dpy, &dst, 1);
		vaDestroySurfaces(dpy, &src, 1);
		return 1;
	}

	uint32_t obj_idx = desc.layers[0].object_index[0];
	if (obj_idx >= desc.num_objects || obj_idx >= 4) {
		printf("VPP blit NV12->RGB32: FAIL (invalid object_index=%u num_objects=%u)\n",
		       obj_idx, desc.num_objects);
		close_exported_fds(&desc);
		vaDestroyContext(dpy, ctx);
		vaDestroySurfaces(dpy, &dst, 1);
		vaDestroySurfaces(dpy, &src, 1);
		return 1;
	}
	uint32_t offset = desc.layers[0].offset[0];
	uint32_t pitch = desc.layers[0].pitch[0];
	int fd = desc.objects[obj_idx].fd;
	size_t map_size = desc.objects[obj_idx].size;
	if (map_size == 0) {
		off_t end = lseek(fd, 0, SEEK_END);
		if (end > 0)
			map_size = (size_t)end;
	}

	char mod_str[64];
	format_modifier(desc.objects[obj_idx].drm_format_modifier, mod_str, sizeof(mod_str));

	size_t sample_off = (size_t)offset + (size_t)(PROBE_H / 2) * pitch + (size_t)(PROBE_W / 2) * 4;
	void *mapped = MAP_FAILED;
	if (map_size >= sample_off + 4)
		mapped = mmap(NULL, map_size, PROT_READ, MAP_SHARED, fd, 0);

	int pass = 0;
	uint8_t px[4] = { 0, 0, 0, 0 };
	char drm_fc[5];
	fourcc_to_str(desc.layers[0].drm_format, drm_fc);

	if (mapped != MAP_FAILED) {
		if (dmabuf_sync(fd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_READ) == 0) {
			const uint8_t *p = (const uint8_t *)mapped + sample_off;
			memcpy(px, p, 4);
			dmabuf_sync(fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_READ);
			/* VA_FOURCC_BGRA in little-endian memory is [B, G, R, A/X]. */
			if (px[2] >= 180 && px[1] <= 60 && px[0] <= 60)
				pass = 1;
		}
		munmap(mapped, map_size);
	}

	printf("VPP blit NV12->RGB32: %s (hint=%s, modifier=%s, req_lin=%s, drm_fmt=%s, pitch=%u, center BGRX=%02x,%02x,%02x,%02x)\n",
	       pass ? "PASS" : "FAIL",
	       hint_used,
	       mod_str,
	       lin_req ? "yes" : "no",
	       drm_fc,
	       pitch,
	       px[0], px[1], px[2], px[3]);

	close_exported_fds(&desc);
	vaDestroyContext(dpy, ctx);
	vaDestroySurfaces(dpy, &dst, 1);
	vaDestroySurfaces(dpy, &src, 1);
	return pass ? 0 : 1;
}

int main(void)
{
	char node_path[300];
	int drm_fd = open_render_node(node_path, sizeof(node_path));
	if (drm_fd < 0)
		return 1;

	VADisplay dpy = vaGetDisplayDRM(drm_fd);
	if (!dpy) {
		fprintf(stderr, "vaGetDisplayDRM(%s) failed\n", node_path);
		close(drm_fd);
		return 1;
	}

	vaSetInfoCallback(dpy, NULL, NULL);
	vaSetErrorCallback(dpy, NULL, NULL);

	int major = 0, minor = 0;
	VAStatus st = vaInitialize(dpy, &major, &minor);
	if (st != VA_STATUS_SUCCESS) {
		fprintf(stderr, "vaInitialize(%s): %s\n", node_path, va_status_short(st));
		vaTerminate(dpy);
		close(drm_fd);
		return 1;
	}

	const char *vendor = vaQueryVendorString(dpy);
	printf("node: %s | va: %d.%d | vendor: %s\n",
	       node_path, major, minor, vendor ? vendor : "(null)");

	VAConfigID vpp_cfg = VA_INVALID_ID;
	st = vaCreateConfig(dpy, VAProfileNone, VAEntrypointVideoProc, NULL, 0, &vpp_cfg);
	if (st != VA_STATUS_SUCCESS)
		vpp_cfg = VA_INVALID_ID;

	print_vpp_surface_attribs(dpy, vpp_cfg);
	run_surface_matrix(dpy);
	int blit_rc = run_vpp_blit(dpy, vpp_cfg);

	if (vpp_cfg != VA_INVALID_ID)
		vaDestroyConfig(dpy, vpp_cfg);
	vaTerminate(dpy);
	close(drm_fd);
	return blit_rc;
}
