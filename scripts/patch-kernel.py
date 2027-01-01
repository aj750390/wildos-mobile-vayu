#!/usr/bin/env python3
"""Apply POCO X3 Pro (vayu) kernel fixes and config overrides to v7.0.0-sm8150."""
from __future__ import annotations

import pathlib
import re
import sys


def replace_exact(path: pathlib.Path, old: str, new: str, label: str) -> None:
    text = path.read_text()
    if new in text:
        print(f"[skip] {label} already applied")
        return
    if text.count(old) != 1:
        raise RuntimeError(f"{label}: expected 1 match in {path}, found {text.count(old)}")
    path.write_text(text.replace(old, new, 1))
    print(f"[ok]   {label}")


def set_config(cfg_path: pathlib.Path, updates: dict[str, str]) -> None:
    lines = cfg_path.read_text().splitlines()
    seen = set()
    out = []
    pat = re.compile(r"^(?:# )?(CONFIG_[A-Z0-9_]+)(?:=| is not set)")
    for line in lines:
        m = pat.match(line)
        if m and m.group(1) in updates:
            key = m.group(1)
            val = updates[key]
            out.append(f"# {key} is not set" if val == "n" else f"{key}={val}")
            seen.add(key)
        else:
            out.append(line)
    for key, val in updates.items():
        if key not in seen:
            out.append(f"# {key} is not set" if val == "n" else f"{key}={val}")
    cfg_path.write_text("\n".join(out) + "\n")
    print(f"[ok]   updated {len(updates)} config options in {cfg_path.name}")


def main() -> None:
    if len(sys.argv) != 3:
        sys.exit(f"usage: {sys.argv[0]} <linux-src-dir> <config-file>")
    src = pathlib.Path(sys.argv[1])
    cfg = pathlib.Path(sys.argv[2])

    # 1. Samsung UFS 3.1 error-handler pseudo_sdev deadlock fix (from vayu-debian-server)
    replace_exact(
        src / "drivers/ufs/core/ufshcd.c",
        "\tblk_mq_quiesce_tagset(&hba->host->tag_set);\n\tcancel_work_sync(&hba->eeh_work);",
        "\tblk_mq_quiesce_tagset(&hba->host->tag_set);\n"
        "\t/* Internal commands use pseudo_sdev; let them through for error recovery. */\n"
        "\tif (hba->host->pseudo_sdev)\n"
        "\t\tblk_mq_unquiesce_queue(hba->host->pseudo_sdev->request_queue);\n"
        "\tcancel_work_sync(&hba->eeh_work);",
        "ufshcd_err_handling_prepare pseudo_sdev unquiesce",
    )
    replace_exact(
        src / "drivers/ufs/core/ufshcd.c",
        "static void ufshcd_err_handling_unprepare(struct ufs_hba *hba)\n{\n\tblk_mq_unquiesce_tagset(&hba->host->tag_set);",
        "static void ufshcd_err_handling_unprepare(struct ufs_hba *hba)\n{\n"
        "\tif (hba->host->pseudo_sdev)\n"
        "\t\tblk_mq_quiesce_queue_nowait(hba->host->pseudo_sdev->request_queue);\n"
        "\tblk_mq_unquiesce_tagset(&hba->host->tag_set);",
        "ufshcd_err_handling_unprepare pseudo_sdev quiesce",
    )

    # 2. vayu-common.dtsi: USB OTG fix (pmaports 0003) + UFS HS-Gear 3 cap (Samsung UFS 3.1 stability)
    dtsi = src / "arch/arm64/boot/dts/qcom/sm8150-xiaomi-vayu-common.dtsi"
    replace_exact(
        dtsi,
        '\t\tpower-role = "dual";\n\t\ttry-power-role = "sink";\n\t\tdata-role = "dual";',
        '\t\tpower-role = "dual";\n\t\tdata-role = "dual";',
        "vayu USB-C remove try-power-role",
    )
    replace_exact(
        dtsi,
        "&ufs_mem_hc {\n\tstatus = \"okay\";\n\n\treset-gpios = <&tlmm 175 GPIO_ACTIVE_LOW>;",
        "&ufs_mem_hc {\n\tstatus = \"okay\";\n\tlimit-hs-gear = <3>;\n\n\treset-gpios = <&tlmm 175 GPIO_ACTIVE_LOW>;",
        "vayu UFS limit-hs-gear = <3>",
    )

    # 2b. Add ramoops reserved-memory node (from vayu-debian-server) for pstore crash logs
    replace_exact(
        dtsi,
        '\t\trmtfs_mem: memory@fe101000 {\n\t\t\tcompatible = "qcom,rmtfs-mem";',
        '\t\tramoops@b0000000 {\n'
        '\t\t\tcompatible = "ramoops";\n'
        '\t\t\treg = <0x0 0xb0000000 0x0 0x400000>;\n'
        '\t\t\tconsole-size = <0x200000>;\n'
        '\t\t\tpmsg-size = <0x100000>;\n'
        '\t\t\trecord-size = <0x80000>;\n'
        '\t\t\tecc-size = <0>;\n'
        '\t\t};\n\n'
        '\t\trmtfs_mem: memory@fe101000 {\n\t\t\tcompatible = "qcom,rmtfs-mem";',
        "vayu ramoops@b0000000 reserved-memory",
    )

    # 2c. Disable external CABC on pm8150l_wled so /sys/class/backlight works directly
    replace_exact(
        dtsi,
        "&pm8150l_wled {\n\tqcom,cabc;\n\tqcom,cabc-sel = <1>;\n\tqcom,current-limit-microamp = <22500>;",
        "&pm8150l_wled {\n\tqcom,current-limit-microamp = <22500>;",
        "vayu pm8150l_wled disable external CABC",
    )

    # 2d. Add runtime-selectable msm.slice_per_pkt + one-shot raw REG_DSI_FIFO_STATUS log
    dsi_host = src / "drivers/gpu/drm/msm/dsi/dsi_host.c"
    replace_exact(
        dsi_host,
        "#include <linux/interrupt.h>\n#include <linux/mfd/syscon.h>",
        "#include <linux/interrupt.h>\n#include <linux/mfd/syscon.h>\n#include <linux/moduleparam.h>",
        "dsi_host include moduleparam.h",
    )
    replace_exact(
        dsi_host,
        "static int dsi_populate_dsc_params(struct msm_dsi_host *msm_host, struct drm_dsc_config *dsc);",
        "static int vayu_slice_per_pkt = 1;\n"
        "module_param_named(slice_per_pkt, vayu_slice_per_pkt, int, 0444);\n"
        "MODULE_PARM_DESC(slice_per_pkt, \"DSC slices per DSI video packet (1=upstream default, 2=vayu vendor)\");\n\n"
        "static int dsi_populate_dsc_params(struct msm_dsi_host *msm_host, struct drm_dsc_config *dsc);",
        "dsi_host add msm.slice_per_pkt param",
    )
    replace_exact(
        dsi_host,
        "\ttotal_bytes_per_intf = dsc->slice_chunk_size * slice_per_intf;\n"
        "\tbytes_per_pkt = dsc->slice_chunk_size; /* * slice_per_pkt; */\n\n"
        "\teol_byte_num = total_bytes_per_intf % 3;\n\n"
        "\t/*\n"
        "\t * Typically, pkt_per_line = slice_per_intf * slice_per_pkt.\n"
        "\t *\n"
        "\t * Since the current driver only supports slice_per_pkt = 1,\n"
        "\t * pkt_per_line will be equal to slice per intf for now.\n"
        "\t */\n"
        "\tpkt_per_line = slice_per_intf;",
        "\ttotal_bytes_per_intf = dsc->slice_chunk_size * slice_per_intf;\n"
        "\tif (!is_cmd_mode && vayu_slice_per_pkt > 1 &&\n"
        "\t    slice_per_intf >= vayu_slice_per_pkt &&\n"
        "\t    (slice_per_intf % vayu_slice_per_pkt) == 0) {\n"
        "\t\tbytes_per_pkt = dsc->slice_chunk_size * vayu_slice_per_pkt;\n"
        "\t\tpkt_per_line = slice_per_intf / vayu_slice_per_pkt;\n"
        "\t} else {\n"
        "\t\tbytes_per_pkt = dsc->slice_chunk_size;\n"
        "\t\tpkt_per_line = slice_per_intf;\n"
        "\t}\n\n"
        "\teol_byte_num = total_bytes_per_intf % 3;\n"
        "\tpr_info_once(\"dsi_update_dsc_timing: is_cmd=%d slice_per_intf=%u chunk=%u slice_per_pkt=%d bytes_per_pkt=%u pkt_per_line=%u eol=%u\\n\",\n"
        "\t\t     is_cmd_mode, slice_per_intf, dsc->slice_chunk_size,\n"
        "\t\t     vayu_slice_per_pkt, bytes_per_pkt, pkt_per_line, eol_byte_num);",
        "dsi_host support msm.slice_per_pkt for DSC video mode",
    )
    replace_exact(
        dsi_host,
        "\t/* fifo underflow, overflow */\n\tif (status) {\n\t\tdsi_write(msm_host, REG_DSI_FIFO_STATUS, status);",
        "\t/* fifo underflow, overflow */\n\tif (status) {\n\t\tpr_err_once(\"dsi_fifo_status: raw=0x%x\\n\", status);\n\t\tdsi_write(msm_host, REG_DSI_FIFO_STATUS, status);",
        "dsi_host log raw REG_DSI_FIFO_STATUS once",
    )

    # 2e. Defer msm_dsi_host_enable() (DSI_CTRL_VID_MODE_EN) from pre_enable to enable
    # so panel DCS init + PPS run in LP mode before video mode starts (fixes -110 timeout on 0xff 0x24)
    dsi_mgr = src / "drivers/gpu/drm/msm/dsi/dsi_manager.c"
    replace_exact(
        dsi_mgr,
        "\tnotifier_data = MI_DRM_BLANK_UNBLANK;\n"
        "\tmi_drm_notifier_call_chain(MI_DRM_EVENT_BLANK, &notifier_data);\n\n"
        "\tret = msm_dsi_host_enable(host);\n"
        "\tif (ret) {\n"
        "\t\tpr_err(\"%s: enable host %d failed, %d\\n\", __func__, id, ret);\n"
        "\t\tgoto host_en_fail;\n"
        "\t}\n\n"
        "\tif (is_bonded_dsi && msm_dsi1) {\n"
        "\t\tret = msm_dsi_host_enable(msm_dsi1->host);\n"
        "\t\tif (ret) {\n"
        "\t\t\tpr_err(\"%s: enable host1 failed, %d\\n\", __func__, ret);\n"
        "\t\t\tgoto host1_en_fail;\n"
        "\t\t}\n"
        "\t}\n\n"
        "\treturn;\n\n"
        "host1_en_fail:\n"
        "\tmsm_dsi_host_disable(host);\n"
        "host_en_fail:\n"
        "\tdsi_mgr_bridge_power_off(bridge);\n"
        "}",
        "\tnotifier_data = MI_DRM_BLANK_UNBLANK;\n"
        "\tmi_drm_notifier_call_chain(MI_DRM_EVENT_BLANK, &notifier_data);\n"
        "\tpr_info(\"dsi_mgr: pre_enable power_on done (id=%d)\\n\", id);\n"
        "}\n\n"
        "static void dsi_mgr_bridge_enable(struct drm_bridge *bridge)\n"
        "{\n"
        "\tint id = dsi_mgr_bridge_get_id(bridge);\n"
        "\tstruct msm_dsi *msm_dsi = dsi_mgr_get_dsi(id);\n"
        "\tstruct msm_dsi *msm_dsi1 = dsi_mgr_get_dsi(DSI_1);\n"
        "\tstruct mipi_dsi_host *host = msm_dsi->host;\n"
        "\tbool is_bonded_dsi = IS_BONDED_DSI();\n"
        "\tint ret;\n\n"
        "\tif (is_bonded_dsi && !IS_MASTER_DSI_LINK(id))\n"
        "\t\treturn;\n\n"
        "\tpr_info(\"dsi_mgr: enable host video/cmd mode (id=%d)\\n\", id);\n"
        "\tret = msm_dsi_host_enable(host);\n"
        "\tif (ret) {\n"
        "\t\tpr_err(\"%s: enable host %d failed, %d\\n\", __func__, id, ret);\n"
        "\t\treturn;\n"
        "\t}\n\n"
        "\tif (is_bonded_dsi && msm_dsi1) {\n"
        "\t\tret = msm_dsi_host_enable(msm_dsi1->host);\n"
        "\t\tif (ret)\n"
        "\t\t\tpr_err(\"%s: enable host1 failed, %d\\n\", __func__, ret);\n"
        "\t}\n"
        "}",
        "dsi_mgr defer msm_dsi_host_enable to bridge->enable",
    )
    replace_exact(
        dsi_mgr,
        "\t.pre_enable = dsi_mgr_bridge_pre_enable,\n"
        "\t.post_disable = dsi_mgr_bridge_post_disable,",
        "\t.pre_enable = dsi_mgr_bridge_pre_enable,\n"
        "\t.enable = dsi_mgr_bridge_enable,\n"
        "\t.post_disable = dsi_mgr_bridge_post_disable,",
        "dsi_mgr wire .enable callback",
    )

    # 2f. Log panel-tianma-nt36672 prepare completion
    tianma_panel = src / "drivers/gpu/drm/panel/panel-tianma-nt36672.c"
    replace_exact(
        tianma_panel,
        "\tmsleep(28); /* TODO: Is this panel-dependent? */\n\n\treturn 0;",
        "\tmsleep(28); /* TODO: Is this panel-dependent? */\n"
        "\tdev_info(dev, \"panel-nt36672-tianma prepare done (DCS + PPS + DSC OK)\\n\");\n\n\treturn 0;",
        "panel-tianma-nt36672 log prepare OK",
    )

    # 3. Ensure simplefb/DRM panels/touch/overlayfs/pstore/USB gadget/systemd requirements are built in
    set_config(
        cfg,
        {
            "CONFIG_DRM_PANEL_TIANMA_NT36672": "y",
            "CONFIG_DRM_PANEL_HUAXING_NT36672": "y",
            "CONFIG_TOUCHSCREEN_NT36672_SPI": "y",
            "CONFIG_DRM_MSM": "y",
            "CONFIG_DRM_MSM_DPU": "y",
            "CONFIG_FB_SIMPLE": "y",
            "CONFIG_FRAMEBUFFER_CONSOLE": "y",
            "CONFIG_FRAMEBUFFER_CONSOLE_DEFERRED_TAKEOVER": "n",
            "CONFIG_OVERLAY_FS": "y",
            "CONFIG_BLK_DEV_LOOP": "y",
            "CONFIG_BLK_DEV_INITRD": "y",
            "CONFIG_RD_GZIP": "y",
            "CONFIG_DEVTMPFS": "y",
            "CONFIG_DEVTMPFS_MOUNT": "y",
            "CONFIG_FHANDLE": "y",
            "CONFIG_CGROUPS": "y",
            "CONFIG_PSI": "y",
            "CONFIG_PSTORE": "y",
            "CONFIG_PSTORE_RAM": "y",
            "CONFIG_PSTORE_CONSOLE": "y",
            "CONFIG_PSTORE_PMSG": "y",
            "CONFIG_PANIC_TIMEOUT": "0",
            "CONFIG_USB_DWC3_QCOM": "y",
            "CONFIG_USB_CONFIGFS": "y",
            "CONFIG_USB_CONFIGFS_RNDIS": "y",
            "CONFIG_USB_CONFIGFS_NCM": "y",
            "CONFIG_USB_CONFIGFS_ECM": "y",
            "CONFIG_USB_F_RNDIS": "y",
            "CONFIG_USB_F_NCM": "y",
            "CONFIG_EXT4_FS": "y",
            "CONFIG_SCSI_UFS_QCOM": "y",
            "CONFIG_PHY_QCOM_QMP_UFS": "y",
        },
    )


if __name__ == "__main__":
    main()
