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

    # 3. Ensure simplefb/DRM panels/overlayfs/pstore/USB gadget/systemd requirements are built in
    set_config(
        cfg,
        {
            "CONFIG_DRM_PANEL_TIANMA_NT36672": "y",
            "CONFIG_DRM_PANEL_HUAXING_NT36672": "y",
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
