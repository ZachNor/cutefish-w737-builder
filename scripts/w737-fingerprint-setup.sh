#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "Run as root: curl ... | sudo bash" >&2
  exit 1
fi

KVER="$(uname -r)"
if [[ ! -d "/lib/modules/${KVER}/build" ]]; then
  echo "ERROR: Kernel headers missing at /lib/modules/${KVER}/build" >&2
  exit 1
fi

echo "=== [1/5] Locating or extracting Egis TrustZone TA firmware (egisfp64.mbn) ==="
mkdir -p /lib/firmware /var/lib/w737-fp /var/lib/qsee-supplicant/egis
chmod 0700 /var/lib/w737-fp /var/lib/qsee-supplicant/egis

if [[ ! -s /lib/firmware/egisfp64.mbn ]] && [[ -s /boot/efi/W737_FIRMWARE/egisfp64.mbn ]]; then
  install -m 0644 /boot/efi/W737_FIRMWARE/egisfp64.mbn /lib/firmware/egisfp64.mbn
fi

if [[ ! -s /lib/firmware/egisfp64.mbn ]]; then
  python3 - << 'FWEXTRACT'
import os
from pathlib import Path
import shutil
import subprocess
import sys

DST = Path("/lib/firmware/egisfp64.mbn")
EFI_COPY = Path("/boot/efi/W737_FIRMWARE/egisfp64.mbn")
MNT_TZ = Path("/run/w737-tzapps-ro")
MNT_NTFS = Path("/run/w737-fp-win-ro")


def find_ci_dir(base: Path, parts: tuple[str, ...]) -> Path | None:
    cur = base
    for part in parts:
        t = part.lower()
        try:
            hit = next((e for e in cur.iterdir() if e.is_dir() and e.name.lower() == t), None)
        except OSError:
            return None
        if hit is None:
            return None
        cur = hit
    return cur


def install_newest_egisfp(dirs: list[Path], label: str) -> bool:
    best: tuple[float, Path] | None = None
    for base_dir in dirs:
        for root, _dirs, files in os.walk(base_dir):
            for fn in files:
                if fn.lower() == "egisfp64.mbn":
                    fp = Path(root) / fn
                    try:
                        st = fp.stat()
                        if st.st_size > 16384:
                            cand = (st.st_mtime, fp)
                            if best is None or cand[0] > best[0]:
                                best = cand
                    except OSError:
                        pass
    if best is None:
        return False
    tmp = DST.with_suffix(".tmp")
    shutil.copyfile(best[1], tmp)
    os.chmod(tmp, 0o644)
    os.replace(tmp, DST)
    if EFI_COPY.parent.is_dir():
        try:
            shutil.copyfile(DST, EFI_COPY)
        except OSError:
            pass
    print(f"Extracted egisfp64.mbn from {label} ({best[1]}) -> {DST}")
    return True


def ntfs_devs() -> list[str]:
    out: list[str] = []
    seen: set[str] = set()
    for cmd in (["blkid", "-t", "TYPE=ntfs", "-o", "device"], ["lsblk", "-nrpo", "NAME,FSTYPE"]):
        r = subprocess.run(cmd, capture_output=True, text=True, check=False)
        for line in r.stdout.splitlines():
            cols = line.split()
            if not cols:
                continue
            if len(cols) >= 2 and cols[1].lower() != "ntfs":
                continue
            if cols[0] not in seen:
                seen.add(cols[0])
                out.append(cols[0])
    return out


MNT_TZ.mkdir(parents=True, exist_ok=True)
for part_label in ("TZAPPS", "BACKUP_TZAPPS"):
    if DST.is_file() and DST.stat().st_size > 0:
        break
    dev_path = Path("/dev/disk/by-partlabel") / part_label
    if not dev_path.exists():
        continue
    if subprocess.run(["mount", "-o", "ro", str(dev_path), str(MNT_TZ)], capture_output=True, check=False).returncode != 0:
        continue
    try:
        install_newest_egisfp([MNT_TZ], f"partlabel/{part_label}")
    finally:
        subprocess.run(["umount", str(MNT_TZ)], capture_output=True, check=False)

if not DST.is_file() or DST.stat().st_size == 0:
    subprocess.run(["modprobe", "ntfs3"], capture_output=True, check=False)
    MNT_NTFS.mkdir(parents=True, exist_ok=True)
    for dev in ntfs_devs():
        mounted = False
        for mcmd in (["mount", "-t", "ntfs3", "-o", "ro", dev, str(MNT_NTFS)], ["ntfs-3g", "-o", "ro", dev, str(MNT_NTFS)]):
            if subprocess.run(mcmd, capture_output=True, check=False).returncode == 0:
                mounted = True
                break
        if not mounted:
            continue
        try:
            candidates = []
            for sub in (("Windows", "System32", "DriverStore", "FileRepository"), ("Windows", "System32")):
                d = find_ci_dir(MNT_NTFS, sub)
                if d is not None:
                    candidates.append(d)
            if install_newest_egisfp(candidates, dev):
                break
        finally:
            subprocess.run(["umount", str(MNT_NTFS)], capture_output=True, check=False)

if not DST.is_file() or DST.stat().st_size == 0:
    print("WARNING: Could not find egisfp64.mbn on TZAPPS or NTFS partitions.", file=sys.stderr)
FWEXTRACT
fi

if [[ ! -s /lib/firmware/egisfp64.mbn ]]; then
  echo "ERROR: /lib/firmware/egisfp64.mbn is missing. Copy it from Windows DriverStore (FileRepository/*/egisfp64.mbn) and re-run." >&2
  exit 1
fi
ls -lh /lib/firmware/egisfp64.mbn

echo "=== [2/5] Building pure-DKMS QSEE listener + Egis ET510 bridge (w737-egisfp 1.0) ==="
if ! command -v dkms >/dev/null 2>&1 || ! command -v gcc >/dev/null 2>&1 || ! command -v make >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends dkms build-essential curl
fi

MOD_SRC="/usr/src/w737-egisfp-1.0"
rm -rf "${MOD_SRC}"
mkdir -p "${MOD_SRC}"

cat << 'DKMSCONF' > "${MOD_SRC}/dkms.conf"
PACKAGE_NAME="w737-egisfp"
PACKAGE_VERSION="1.0"
MAKE[0]="make -C ${kernel_source_dir} M=${dkms_tree}/${PACKAGE_NAME}/${PACKAGE_VERSION}/build modules"
CLEAN="make -C ${kernel_source_dir} M=${dkms_tree}/${PACKAGE_NAME}/${PACKAGE_VERSION}/build clean"
BUILT_MODULE_NAME[0]="w737_egisfp"
DEST_MODULE_LOCATION[0]="/updates/dkms"
AUTOINSTALL="yes"
DKMSCONF

cat << 'KBUILDFILE' > "${MOD_SRC}/Kbuild"
obj-m += w737_egisfp.o
KBUILDFILE

cat << 'EGISHDR' > "${MOD_SRC}/w737_egisfp.h"
/* SPDX-License-Identifier: GPL-2.0 WITH Linux-syscall-note */
#ifndef _W737_EGISFP_H
#define _W737_EGISFP_H

#include <linux/ioctl.h>
#include <linux/types.h>

#define GB2_EGISFP_MAX_LEN	0x2000

struct gb2_egisfp_xfer {
	__u64 req;
	__u64 rsp;
	__u32 req_len;
	__u32 rsp_len;
};

#define GB2_EGISFP_IOC_XFER	_IOW('E', 0x01, struct gb2_egisfp_xfer)
#define GB2_EGISFP_IOC_RELOAD	_IO('E', 0x02)

struct ql_recv {
	__u32 func;
	__u32 id;
	__u32 len;
	__u32 pad;
	__u64 buf;
};

struct ql_send {
	__u32 id;
	__u32 len;
	__s32 status;
	__u32 pad;
	__u64 buf;
};

struct ql_reload {
	__u32 app_id;
	__u32 pad;
};

#define QL_IOC_RECV		_IOWR('q', 0x11, struct ql_recv)
#define QL_IOC_SEND		_IOW('q', 0x12, struct ql_send)
#define QL_IOC_RELOAD		_IOWR('q', 0x13, struct ql_reload)

#endif
EGISHDR

cat << 'EGISSRC' > "${MOD_SRC}/w737_egisfp.c"
// SPDX-License-Identifier: GPL-2.0
/*
 * Unified pure-DKMS QSEE listener (/dev/qsee_listener) + Egis ET510 transport
 * (/dev/egisfp) for Samsung Galaxy Book2 (SM-W737) on stock Debian 6.12 kernels.
 */
#include <linux/completion.h>
#include <linux/device.h>
#include <linux/firmware.h>
#include <linux/firmware/qcom/qcom_scm.h>
#include <linux/firmware/qcom/qcom_tzmem.h>
#include <linux/fs.h>
#include <linux/jiffies.h>
#include <linux/kprobes.h>
#include <linux/list.h>
#include <linux/miscdevice.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/of_platform.h>
#include <linux/platform_device.h>
#include <linux/sizes.h>
#include <linux/slab.h>
#include <linux/uaccess.h>
#include <linux/wait.h>

#include "w737_egisfp.h"

#define W737_EGISFP_APP				"Egisfp64"
#define W737_TA_FW_NAME				"egisfp64.mbn"
#define W737_TA_IMG_SIZE			0x130000u

#define W737_MAX_QCOM_SCM_ARGS			10
#define W737_MAX_QCOM_SCM_RETS			3

#define W737_SCM_VAL				0
#define W737_SCM_RW				2

#define W737_SCM_ARGS_IMPL(num, a, b, c, d, e, f, g, h, i, j, ...) ( \
	(((a) & 0x3) << 4) | (((b) & 0x3) << 6) | (((c) & 0x3) << 8) | \
	(((d) & 0x3) << 10) | (((e) & 0x3) << 12) | (((f) & 0x3) << 14) | \
	(((g) & 0x3) << 16) | (((h) & 0x3) << 18) | (((i) & 0x3) << 20) | \
	(((j) & 0x3) << 22) | ((num) & 0xf))
#define W737_SCM_ARGS(...) W737_SCM_ARGS_IMPL(__VA_ARGS__, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

#define W737_QSEECOM_RESULT_SUCCESS		0
#define W737_QSEECOM_RESULT_INCOMPLETE		1
#define W737_QSEECOM_RESULT_BLOCKED		2
#define W737_QSEECOM_RESULT_FAILURE		0xFFFFFFFFu

#define W737_QSEECOM_RES_APP_ID			0xEE01u
#define W737_QSEECOM_RES_LISTENER_ID		0xEE02u

#define W737_TZ_OWNER_TZ_APPS			48
#define W737_TZ_OWNER_QSEE_OS			50

#define W737_TZ_SVC_APP_ID_PLACEHOLDER		0
#define W737_TZ_SVC_APP_MGR			1
#define W737_TZ_SVC_LISTENER			2

#define W737_TZ_CMD_APP_START			1
#define W737_TZ_CMD_APP_SEND			1
#define W737_TZ_CMD_APP_SHUTDOWN		2

#define W737_TZ_CMD_LISTENER_REGISTER		1
#define W737_TZ_CMD_LISTENER_DEREGISTER		2
#define W737_TZ_CMD_LISTENER_RESPONSE		3

#define W737_LISTENER_SUCCESS			0
#define W737_LISTENER_FAILURE			1
#define W737_MAX_LISTENER_ROUNDS		256

#define QL_GPFS_ID				28672u
#define QL_FS_ID				10u
#define QL_RPMB_ID				8192u
#define QL_GPFS_SIZE				(504u * 1024u)
#define QL_FS_SIZE				(20u * 1024u)
#define QL_RPMB_SIZE				20480u
#define QL_TIMEOUT_MS				20000

struct w737_scm_desc {
	u32 svc;
	u32 cmd;
	u32 arginfo;
	u64 args[W737_MAX_QCOM_SCM_ARGS];
	u32 owner;
};

struct w737_scm_res {
	u64 result[W737_MAX_QCOM_SCM_RETS];
};

struct w737_qseecom_resp {
	u64 result;
	u64 resp_type;
	u64 data;
};

struct w737_qsee_listener {
	u32 id;
	void *sb;
	size_t sb_len;
	int (*service)(struct w737_qsee_listener *listener);
	struct list_head node;
};

struct ql_request {
	struct mutex lock;
	wait_queue_head_t wq;
	bool pending;
	bool busy;
	u32 func;
	u32 id;
	u32 len;
	int status;
	void *buf;
	struct completion done;
};

typedef int (*w737_scm_call_fn)(struct device *dev,
				const struct w737_scm_desc *desc,
				struct w737_scm_res *res);
typedef int (*w737_scm_smc_fn)(struct device *dev,
			       const struct w737_scm_desc *desc,
			       int qcom_convention,
			       struct w737_scm_res *res,
			       bool atomic);

static DEFINE_MUTEX(w737_qseecom_lock);
static LIST_HEAD(w737_listeners);

static struct platform_device *w737_scm_pdev;
static struct device *w737_scm_dev;
static w737_scm_call_fn p_qcom_scm_call;
static w737_scm_smc_fn p_scm_smc_call;

static struct {
	struct qcom_tzmem_pool *pool;
	struct w737_qsee_listener gpfs;
	struct w737_qsee_listener fs;
	struct w737_qsee_listener rpmb;
	struct ql_request req;
	struct miscdevice misc;
	bool misc_reg;
	bool gpfs_reg;
	bool fs_reg;
	bool rpmb_reg;
	u32 seq;
} ql;

static struct {
	struct qcom_tzmem_pool *pool;
	void *req;
	void *rsp;
	struct qcom_tzmem_pool *img_pool;
	void *img_buf;
	size_t img_size;
	u32 app_id;
	bool app_valid;
	struct mutex lock;
	struct miscdevice misc;
	bool misc_reg;
} egis;

static void *w737_resolve_sym(const char *name)
{
	struct kprobe kp = { .symbol_name = name };
	void *addr;
	int ret;

	ret = register_kprobe(&kp);
	if (ret < 0)
		return NULL;
	addr = (void *)kp.addr;
	unregister_kprobe(&kp);
	return addr;
}

static int w737_raw_qseecom_call(const struct w737_scm_desc *desc,
				 struct w737_qseecom_resp *res)
{
	struct w737_scm_res scm_res = {};
	int status;

	lockdep_assert_held(&w737_qseecom_lock);

	if (p_qcom_scm_call)
		status = p_qcom_scm_call(w737_scm_dev, desc, &scm_res);
	else if (p_scm_smc_call)
		status = p_scm_smc_call(w737_scm_dev, desc, 3 /* SMC_CONVENTION_ARM_64 */, &scm_res, false);
	else
		return -ENODEV;

	res->result = scm_res.result[0];
	res->resp_type = scm_res.result[1];
	res->data = scm_res.result[2];
	return status;
}

static struct w737_qsee_listener *w737_listener_find(u32 id)
{
	struct w737_qsee_listener *l;

	lockdep_assert_held(&w737_qseecom_lock);
	list_for_each_entry(l, &w737_listeners, node) {
		if (l->id == id)
			return l;
	}
	return NULL;
}

static int w737_listener_respond(u32 id, u32 status, struct w737_qseecom_resp *res)
{
	struct w737_scm_desc desc = {
		.owner = W737_TZ_OWNER_QSEE_OS,
		.svc = W737_TZ_SVC_LISTENER,
		.cmd = W737_TZ_CMD_LISTENER_RESPONSE,
		.arginfo = W737_SCM_ARGS(2, W737_SCM_VAL, W737_SCM_VAL),
		.args = { id, status },
	};

	lockdep_assert_held(&w737_qseecom_lock);
	return w737_raw_qseecom_call(&desc, res);
}

static int w737_service_listeners(struct w737_qseecom_resp *res)
{
	struct w737_qsee_listener *listener;
	unsigned int rounds = 0;
	u32 status, id;
	int ret;

	lockdep_assert_held(&w737_qseecom_lock);

	while (res->result == W737_QSEECOM_RESULT_INCOMPLETE) {
		if (res->resp_type != W737_QSEECOM_RES_LISTENER_ID || res->data > U32_MAX) {
			pr_err("w737_egisfp: unexpected listener response type=%llx data=%llx\n",
			       res->resp_type, res->data);
			return -EPROTO;
		}
		id = (u32)res->data;

		if (++rounds > W737_MAX_LISTENER_ROUNDS) {
			pr_err("w737_egisfp: listener %u exceeded %u rounds, failing it\n",
			       id, W737_MAX_LISTENER_ROUNDS);
			w737_listener_respond(id, W737_LISTENER_FAILURE, res);
			return -ELOOP;
		}

		listener = w737_listener_find(id);
		if (listener) {
			status = listener->service(listener);
		} else {
			pr_warn_once("w737_egisfp: unregistered QSEE listener %u\n", id);
			status = W737_LISTENER_FAILURE;
		}

		ret = w737_listener_respond(id, status, res);
		if (ret) {
			pr_err("w737_egisfp: failed to answer listener %u (%d)\n", id, ret);
			return ret;
		}
	}

	if (res->result == W737_QSEECOM_RESULT_BLOCKED)
		return -EBUSY;

	return 0;
}

static int w737_qseecom_call(const struct w737_scm_desc *desc,
			     struct w737_qseecom_resp *res)
{
	int status;

	mutex_lock(&w737_qseecom_lock);
	status = w737_raw_qseecom_call(desc, res);
	if (!status)
		status = w737_service_listeners(res);
	mutex_unlock(&w737_qseecom_lock);

	return status;
}

static int w737_listener_register(struct w737_qsee_listener *listener)
{
	struct w737_qseecom_resp res = {};
	struct w737_scm_desc desc = {};
	phys_addr_t sb_phys;
	int status;

	if (!listener->service || !listener->sb || !listener->sb_len)
		return -EINVAL;

	sb_phys = qcom_tzmem_to_phys(listener->sb);
	if (!sb_phys)
		return -EINVAL;

	desc.owner = W737_TZ_OWNER_QSEE_OS;
	desc.svc = W737_TZ_SVC_LISTENER;
	desc.cmd = W737_TZ_CMD_LISTENER_REGISTER;
	desc.arginfo = W737_SCM_ARGS(3, W737_SCM_VAL, W737_SCM_RW, W737_SCM_VAL);
	desc.args[0] = listener->id;
	desc.args[1] = sb_phys;
	desc.args[2] = listener->sb_len;

	mutex_lock(&w737_qseecom_lock);
	if (w737_listener_find(listener->id)) {
		mutex_unlock(&w737_qseecom_lock);
		return -EBUSY;
	}
	status = w737_raw_qseecom_call(&desc, &res);
	if (!status && res.result != W737_QSEECOM_RESULT_SUCCESS)
		status = -EIO;
	if (!status)
		list_add_tail(&listener->node, &w737_listeners);
	mutex_unlock(&w737_qseecom_lock);

	if (status)
		pr_err("w737_egisfp: register listener %u failed (%d, qsee=%llu)\n",
		       listener->id, status, res.result);
	return status;
}

static void w737_listener_unregister(struct w737_qsee_listener *listener)
{
	struct w737_qseecom_resp res = {};
	struct w737_scm_desc desc = {
		.owner = W737_TZ_OWNER_QSEE_OS,
		.svc = W737_TZ_SVC_LISTENER,
		.cmd = W737_TZ_CMD_LISTENER_DEREGISTER,
		.arginfo = W737_SCM_ARGS(1, W737_SCM_VAL),
		.args = { listener->id },
	};

	mutex_lock(&w737_qseecom_lock);
	if (w737_listener_find(listener->id) == listener) {
		w737_raw_qseecom_call(&desc, &res);
		list_del(&listener->node);
	}
	mutex_unlock(&w737_qseecom_lock);
}

static int w737_app_load(void *img, size_t mdt_len, size_t img_len, u32 *app_id)
{
	struct w737_qseecom_resp res = {};
	struct w737_scm_desc desc = {};
	phys_addr_t img_phys;
	int status;

	if (!img || !img_len || mdt_len > img_len)
		return -EINVAL;
	img_phys = qcom_tzmem_to_phys(img);
	if (!img_phys)
		return -EINVAL;

	desc.owner = W737_TZ_OWNER_QSEE_OS;
	desc.svc = W737_TZ_SVC_APP_MGR;
	desc.cmd = W737_TZ_CMD_APP_START;
	desc.arginfo = W737_SCM_ARGS(3);
	desc.args[0] = mdt_len;
	desc.args[1] = img_len;
	desc.args[2] = img_phys;

	status = w737_qseecom_call(&desc, &res);
	if (status)
		return status;
	if (res.result != W737_QSEECOM_RESULT_SUCCESS)
		return -EIO;
	if (res.resp_type != W737_QSEECOM_RES_APP_ID)
		return -EINVAL;

	*app_id = (u32)res.data;
	return 0;
}

static int w737_app_shutdown(u32 app_id)
{
	struct w737_qseecom_resp res = {};
	struct w737_scm_desc desc = {
		.owner = W737_TZ_OWNER_QSEE_OS,
		.svc = W737_TZ_SVC_APP_MGR,
		.cmd = W737_TZ_CMD_APP_SHUTDOWN,
		.arginfo = W737_SCM_ARGS(1),
		.args = { app_id },
	};
	int status;

	status = w737_qseecom_call(&desc, &res);
	if (status)
		return status;
	if (res.result != W737_QSEECOM_RESULT_SUCCESS)
		return -EINVAL;
	return 0;
}

static int w737_app_send(u32 app_id, void *req, size_t req_size,
			 void *rsp, size_t rsp_size)
{
	struct w737_qseecom_resp res = {};
	struct w737_scm_desc desc = {};
	phys_addr_t req_phys = qcom_tzmem_to_phys(req);
	phys_addr_t rsp_phys = qcom_tzmem_to_phys(rsp);
	int status;

	if (!req_phys || !rsp_phys)
		return -EINVAL;

	desc.owner = W737_TZ_OWNER_TZ_APPS;
	desc.svc = W737_TZ_SVC_APP_ID_PLACEHOLDER;
	desc.cmd = W737_TZ_CMD_APP_SEND;
	desc.arginfo = W737_SCM_ARGS(5, W737_SCM_VAL, W737_SCM_RW, W737_SCM_VAL,
				     W737_SCM_RW, W737_SCM_VAL);
	desc.args[0] = app_id;
	desc.args[1] = req_phys;
	desc.args[2] = req_size;
	desc.args[3] = rsp_phys;
	desc.args[4] = rsp_size;

	status = w737_qseecom_call(&desc, &res);
	if (status)
		return status;
	if (res.result != W737_QSEECOM_RESULT_SUCCESS)
		return -EIO;
	return 0;
}

static int ql_service(struct w737_qsee_listener *listener)
{
	struct ql_request *r = &ql.req;
	long left;

	mutex_lock(&r->lock);
	r->busy = true;
	r->func = listener->id;
	r->id = ++ql.seq;
	r->len = listener->sb_len;
	memcpy(r->buf, listener->sb, r->len);
	r->pending = true;
	reinit_completion(&r->done);
	wake_up_interruptible(&r->wq);
	mutex_unlock(&r->lock);

	left = wait_for_completion_interruptible_timeout(&r->done, msecs_to_jiffies(QL_TIMEOUT_MS));
	if (left <= 0) {
		pr_warn("w737_egisfp: listener %u timed out (%ld)\n", listener->id, left);
		mutex_lock(&r->lock);
		r->pending = false;
		r->busy = false;
		mutex_unlock(&r->lock);
		return W737_LISTENER_FAILURE;
	}

	mutex_lock(&r->lock);
	memcpy(listener->sb, r->buf, r->len);
	r->pending = false;
	r->busy = false;
	mutex_unlock(&r->lock);

	return r->status ? W737_LISTENER_FAILURE : W737_LISTENER_SUCCESS;
}

static int w737_reload_ta(u32 *new_id_out)
{
	const struct firmware *fw;
	u32 app_id = 0;
	int ret;

	if (!egis.img_buf)
		return -ENOMEM;

	ret = request_firmware(&fw, W737_TA_FW_NAME, egis.misc.this_device);
	if (ret)
		return ret;

	if (fw->size > egis.img_size) {
		ret = -E2BIG;
		goto out_fw;
	}

	mutex_lock(&egis.lock);
	memcpy(egis.img_buf, fw->data, fw->size);
	if (egis.app_valid)
		w737_app_shutdown(egis.app_id);
	else
		w737_app_shutdown(1);

	ret = w737_app_load(egis.img_buf, 0, fw->size, &app_id);
	if (!ret) {
		egis.app_id = app_id;
		egis.app_valid = true;
		if (new_id_out)
			*new_id_out = app_id;
		pr_info("w737_egisfp: reloaded %s, app id %u\n", W737_TA_FW_NAME, app_id);
	}
	mutex_unlock(&egis.lock);

out_fw:
	release_firmware(fw);
	return ret;
}

static int ql_open(struct inode *inode, struct file *file)
{
	return 0;
}

static int ql_release(struct inode *inode, struct file *file)
{
	struct ql_request *r = &ql.req;

	mutex_lock(&r->lock);
	if (r->busy) {
		r->pending = false;
		r->status = -EIO;
		complete(&r->done);
	}
	mutex_unlock(&r->lock);
	return 0;
}

static long ql_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct ql_request *r = &ql.req;
	u32 len;

	switch (cmd) {
	case QL_IOC_RECV: {
		struct ql_recv recv;

		if (copy_from_user(&recv, (void __user *)arg, sizeof(recv)))
			return -EFAULT;
		if (!recv.buf || recv.len < QL_FS_SIZE)
			return -EINVAL;
		if (wait_event_interruptible(r->wq, r->pending))
			return -ERESTARTSYS;

		mutex_lock(&r->lock);
		if (!r->pending) {
			mutex_unlock(&r->lock);
			return -EAGAIN;
		}
		recv.func = r->func;
		recv.id = r->id;
		len = min(recv.len, r->len);
		recv.len = len;
		if (copy_to_user((void __user *)(uintptr_t)recv.buf, r->buf, len)) {
			mutex_unlock(&r->lock);
			return -EFAULT;
		}
		r->pending = false;
		mutex_unlock(&r->lock);

		if (copy_to_user((void __user *)arg, &recv, sizeof(recv)))
			return -EFAULT;
		return 0;
	}
	case QL_IOC_SEND: {
		struct ql_send send;

		if (copy_from_user(&send, (void __user *)arg, sizeof(send)))
			return -EFAULT;
		if (!send.buf || send.len > r->len)
			return -EINVAL;

		mutex_lock(&r->lock);
		if (!r->busy || send.id != r->id) {
			mutex_unlock(&r->lock);
			return -ESTALE;
		}
		if (copy_from_user(r->buf, (const void __user *)(uintptr_t)send.buf, send.len)) {
			mutex_unlock(&r->lock);
			return -EFAULT;
		}
		r->len = send.len;
		r->status = send.status;
		complete(&r->done);
		mutex_unlock(&r->lock);
		return 0;
	}
	case QL_IOC_RELOAD: {
		struct ql_reload out = {};
		int ret = w737_reload_ta(&out.app_id);

		if (ret)
			return ret;
		if (copy_to_user((void __user *)arg, &out, sizeof(out)))
			return -EFAULT;
		return 0;
	}
	default:
		return -ENOTTY;
	}
}

static long egis_xfer_ioctl(struct gb2_egisfp_xfer __user *uarg)
{
	struct gb2_egisfp_xfer x;
	int ret;

	if (copy_from_user(&x, uarg, sizeof(x)))
		return -EFAULT;
	if (!x.req_len || x.req_len > GB2_EGISFP_MAX_LEN ||
	    !x.rsp_len || x.rsp_len > GB2_EGISFP_MAX_LEN)
		return -EINVAL;

	mutex_lock(&egis.lock);
	if (!egis.app_valid) {
		u32 aid = 0;

		if (qcom_scm_qseecom_app_get_id(W737_EGISFP_APP, &aid) == 0) {
			egis.app_id = aid;
			egis.app_valid = true;
		} else {
			mutex_unlock(&egis.lock);
			return -ENODEV;
		}
	}

	memset(egis.req, 0, GB2_EGISFP_MAX_LEN);
	memset(egis.rsp, 0, GB2_EGISFP_MAX_LEN);
	if (copy_from_user(egis.req, u64_to_user_ptr(x.req), x.req_len)) {
		mutex_unlock(&egis.lock);
		return -EFAULT;
	}

	ret = w737_app_send(egis.app_id, egis.req, x.req_len, egis.rsp, x.rsp_len);
	if (!ret && copy_to_user(u64_to_user_ptr(x.rsp), egis.rsp, x.rsp_len))
		ret = -EFAULT;

	mutex_unlock(&egis.lock);
	return ret;
}

static long egis_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	if (cmd == GB2_EGISFP_IOC_XFER)
		return egis_xfer_ioctl((void __user *)arg);
	if (cmd == GB2_EGISFP_IOC_RELOAD)
		return w737_reload_ta(NULL);
	return -ENOTTY;
}

static const struct file_operations ql_fops = {
	.owner = THIS_MODULE,
	.open = ql_open,
	.release = ql_release,
	.unlocked_ioctl = ql_ioctl,
	.compat_ioctl = compat_ptr_ioctl,
	.llseek = noop_llseek,
};

static const struct file_operations egis_fops = {
	.owner = THIS_MODULE,
	.unlocked_ioctl = egis_ioctl,
	.compat_ioctl = compat_ptr_ioctl,
	.llseek = noop_llseek,
};

static void w737_cleanup(void)
{
	if (egis.misc_reg) {
		misc_deregister(&egis.misc);
		egis.misc_reg = false;
	}
	if (ql.misc_reg) {
		misc_deregister(&ql.misc);
		ql.misc_reg = false;
	}
	if (ql.rpmb_reg) {
		w737_listener_unregister(&ql.rpmb);
		ql.rpmb_reg = false;
	}
	if (ql.fs_reg) {
		w737_listener_unregister(&ql.fs);
		ql.fs_reg = false;
	}
	if (ql.gpfs_reg) {
		w737_listener_unregister(&ql.gpfs);
		ql.gpfs_reg = false;
	}

	kfree(ql.req.buf);
	ql.req.buf = NULL;

	if (ql.rpmb.sb)
		qcom_tzmem_free(ql.rpmb.sb);
	if (ql.fs.sb)
		qcom_tzmem_free(ql.fs.sb);
	if (ql.gpfs.sb)
		qcom_tzmem_free(ql.gpfs.sb);
	if (ql.pool) {
		qcom_tzmem_pool_free(ql.pool);
		ql.pool = NULL;
	}

	if (egis.img_buf)
		qcom_tzmem_free(egis.img_buf);
	if (egis.img_pool) {
		qcom_tzmem_pool_free(egis.img_pool);
		egis.img_pool = NULL;
	}
	if (egis.rsp)
		qcom_tzmem_free(egis.rsp);
	if (egis.req)
		qcom_tzmem_free(egis.req);
	if (egis.pool) {
		qcom_tzmem_pool_free(egis.pool);
		egis.pool = NULL;
	}

	if (w737_scm_pdev) {
		put_device(&w737_scm_pdev->dev);
		w737_scm_pdev = NULL;
		w737_scm_dev = NULL;
	}
}

static int __init w737_egisfp_init(void)
{
	struct qcom_tzmem_pool_config ql_cfg = {
		.initial_size = QL_GPFS_SIZE + QL_FS_SIZE + QL_RPMB_SIZE + 0x1000,
		.policy = QCOM_TZMEM_POLICY_STATIC,
	};
	struct qcom_tzmem_pool_config egis_cfg = {
		.initial_size = 2 * GB2_EGISFP_MAX_LEN,
		.policy = QCOM_TZMEM_POLICY_STATIC,
	};
	struct qcom_tzmem_pool_config img_cfg = {
		.initial_size = W737_TA_IMG_SIZE,
		.policy = QCOM_TZMEM_POLICY_STATIC,
	};
	struct device_node *np;
	int ret;

	if (!of_machine_is_compatible("samsung,w737") || !qcom_scm_is_available())
		return -ENODEV;

	np = of_find_compatible_node(NULL, NULL, "qcom,scm");
	if (!np)
		return -ENODEV;
	w737_scm_pdev = of_find_device_by_node(np);
	of_node_put(np);
	if (!w737_scm_pdev)
		return -EPROBE_DEFER;
	w737_scm_dev = &w737_scm_pdev->dev;

	p_qcom_scm_call = (w737_scm_call_fn)w737_resolve_sym("qcom_scm_call");
	if (!p_qcom_scm_call)
		p_scm_smc_call = (w737_scm_smc_fn)w737_resolve_sym("__scm_smc_call");
	if (!p_qcom_scm_call && !p_scm_smc_call) {
		pr_err("w737_egisfp: cannot resolve SCM call symbol\n");
		ret = -ENOENT;
		goto err_cleanup;
	}

	if (qcom_scm_qseecom_app_get_id(W737_EGISFP_APP, &egis.app_id) == 0) {
		egis.app_valid = true;
	} else {
		egis.app_id = 1;
		egis.app_valid = false;
		pr_warn("w737_egisfp: %s not preloaded yet, reload required\n", W737_EGISFP_APP);
	}

	mutex_init(&egis.lock);
	egis.pool = qcom_tzmem_pool_new(&egis_cfg);
	if (IS_ERR(egis.pool)) {
		ret = PTR_ERR(egis.pool);
		egis.pool = NULL;
		goto err_cleanup;
	}
	egis.req = qcom_tzmem_alloc(egis.pool, GB2_EGISFP_MAX_LEN, GFP_KERNEL);
	egis.rsp = qcom_tzmem_alloc(egis.pool, GB2_EGISFP_MAX_LEN, GFP_KERNEL);
	if (!egis.req || !egis.rsp) {
		ret = -ENOMEM;
		goto err_cleanup;
	}

	egis.img_pool = qcom_tzmem_pool_new(&img_cfg);
	if (!IS_ERR(egis.img_pool)) {
		egis.img_buf = qcom_tzmem_alloc(egis.img_pool, W737_TA_IMG_SIZE, GFP_KERNEL);
		if (egis.img_buf)
			egis.img_size = W737_TA_IMG_SIZE;
	} else {
		egis.img_pool = NULL;
	}

	ql.pool = qcom_tzmem_pool_new(&ql_cfg);
	if (IS_ERR(ql.pool)) {
		ret = PTR_ERR(ql.pool);
		ql.pool = NULL;
		goto err_cleanup;
	}
	ql.gpfs.id = QL_GPFS_ID;
	ql.gpfs.sb_len = QL_GPFS_SIZE;
	ql.gpfs.service = ql_service;
	ql.gpfs.sb = qcom_tzmem_alloc(ql.pool, QL_GPFS_SIZE, GFP_KERNEL);

	ql.fs.id = QL_FS_ID;
	ql.fs.sb_len = QL_FS_SIZE;
	ql.fs.service = ql_service;
	ql.fs.sb = qcom_tzmem_alloc(ql.pool, QL_FS_SIZE, GFP_KERNEL);

	ql.rpmb.id = QL_RPMB_ID;
	ql.rpmb.sb_len = QL_RPMB_SIZE;
	ql.rpmb.service = ql_service;
	ql.rpmb.sb = qcom_tzmem_alloc(ql.pool, QL_RPMB_SIZE, GFP_KERNEL);

	ql.req.buf = kzalloc(QL_GPFS_SIZE, GFP_KERNEL);
	if (!ql.gpfs.sb || !ql.fs.sb || !ql.rpmb.sb || !ql.req.buf) {
		ret = -ENOMEM;
		goto err_cleanup;
	}

	mutex_init(&ql.req.lock);
	init_waitqueue_head(&ql.req.wq);
	init_completion(&ql.req.done);

	ret = w737_listener_register(&ql.gpfs);
	if (ret)
		goto err_cleanup;
	ql.gpfs_reg = true;

	ret = w737_listener_register(&ql.fs);
	if (ret)
		goto err_cleanup;
	ql.fs_reg = true;

	ret = w737_listener_register(&ql.rpmb);
	if (ret)
		goto err_cleanup;
	ql.rpmb_reg = true;

	ql.misc.minor = MISC_DYNAMIC_MINOR;
	ql.misc.name = "qsee_listener";
	ql.misc.fops = &ql_fops;
	ql.misc.mode = 0600;
	ret = misc_register(&ql.misc);
	if (ret)
		goto err_cleanup;
	ql.misc_reg = true;

	egis.misc.minor = MISC_DYNAMIC_MINOR;
	egis.misc.name = "egisfp";
	egis.misc.fops = &egis_fops;
	egis.misc.mode = 0600;
	ret = misc_register(&egis.misc);
	if (ret)
		goto err_cleanup;
	egis.misc_reg = true;

	pr_info("w737_egisfp: QSEE listeners (GPFS/FS/RPMB) + /dev/egisfp ready (app_id=%u)\n",
		egis.app_id);
	return 0;

err_cleanup:
	w737_cleanup();
	return ret;
}

static void __exit w737_egisfp_exit(void)
{
	w737_cleanup();
}

module_init(w737_egisfp_init);
module_exit(w737_egisfp_exit);
MODULE_DESCRIPTION("Unified QSEE listener + Egis ET510 transport for Galaxy Book2 SM-W737");
MODULE_LICENSE("GPL");
EGISSRC

cat << 'BLKLST' > /etc/modprobe.d/w737-egisfp-blacklist.conf
blacklist gb2_egisfp
blacklist gb2-egisfp
BLKLST
echo "w737_egisfp" > /etc/modules-load.d/w737-egisfp.conf

NEW_SHA="$(sha256sum "${MOD_SRC}/w737_egisfp.h" "${MOD_SRC}/w737_egisfp.c" | sha256sum | awk '{print $1}')"
OLD_SHA="$(cat /var/lib/dkms/w737-egisfp-1.0.src.sha256 2>/dev/null || true)"
if [[ "${OLD_SHA}" == "${NEW_SHA}" ]] && compgen -G "/lib/modules/${KVER}/updates/dkms/w737_egisfp.ko*" >/dev/null; then
  modprobe w737_egisfp
  echo "w737_egisfp DKMS already up-to-date for ${KVER} (skipping rebuild)"
else
  systemctl stop w737-fp-unlockd.service qsee-supplicant-egis.service 2>/dev/null || true
  modprobe -r gb2_egisfp 2>/dev/null || rmmod gb2_egisfp 2>/dev/null || true
  modprobe -r w737_egisfp 2>/dev/null || true

  dkms remove -m w737-egisfp -v 1.0 --all >/dev/null 2>&1 || true
  dkms add -m w737-egisfp -v 1.0
  dkms build -m w737-egisfp -v 1.0 -k "${KVER}" --force
  dkms install -m w737-egisfp -v 1.0 -k "${KVER}" --force
  depmod -a "${KVER}"
  printf '%s\n' "${NEW_SHA}" > /var/lib/dkms/w737-egisfp-1.0.src.sha256
  modprobe w737_egisfp
fi

ls -la /dev/egisfp /dev/qsee_listener

echo "=== [3/5] Installing qsee-supplicant-egis + TrustZone reload systemd units ==="
if [[ -x /usr/local/sbin/qsee-supplicant-egis ]]; then
  echo "qsee-supplicant-egis already installed (skipping rebuild)"
else
  SUPP_SRC="/usr/local/src/qsee-supplicant"
  SUPP_BASE="https://raw.githubusercontent.com/Valadis2701/GalaxyBook2-Linux/9e2d524b402c71e507c53a270487f8328f6fdbf9/userspace/qsee-supplicant"
  mkdir -p "${SUPP_SRC}"
  for fname in Makefile fs.c gpfs.c handle_db.c handle_db.h path.c qsee_listener.h qsee_protocol.h qsee_supplicant.h rpmb_router.c supplicant.c; do
    curl -fsSL --retry 3 "${SUPP_BASE}/${fname}" -o "${SUPP_SRC}/${fname}"
  done
  make -C "${SUPP_SRC}" clean all install
fi

cat << 'SUPPSVC' > /etc/systemd/system/qsee-supplicant-egis.service
[Unit]
Description=QSEE listener supplicant for Egis ET510 TrustZone TA
After=systemd-modules-load.service

[Service]
Type=simple
ExecStartPre=/sbin/modprobe w737_egisfp
ExecStart=/usr/local/sbin/qsee-supplicant-egis /var/lib/qsee-supplicant/egis
Restart=always
RestartSec=1
StateDirectory=qsee-supplicant
UMask=0077

[Install]
WantedBy=multi-user.target
SUPPSVC

cat << 'FPINITSVC' > /etc/systemd/system/w737-fp-init.service
[Unit]
Description=Reload Egisfp64 TrustZone TA with QSEE listeners & start unlock daemon
After=systemd-modules-load.service qsee-supplicant-egis.service
Requires=qsee-supplicant-egis.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c '/sbin/modprobe w737_egisfp && sleep 1 && /usr/local/sbin/w737-fp-ctl reload'
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
FPINITSVC

echo "=== [4/5] Installing w737-fp-ctl, w737-fp-unlockd & W737 Control Fingerprint UI ==="
cat << 'FPCTL' > /usr/local/sbin/w737-fp-ctl
#!/usr/bin/env python3
"""Userspace WBF controller & lockscreen unlock client for Egis ET510 (/dev/egisfp)."""
import ctypes
import fcntl
import json
import os
from pathlib import Path
import secrets
import shutil
import struct
import sys
import time

DEV_EGIS = "/dev/egisfp"
STATE_DIR = Path("/var/lib/w737-fp")
PRINTS_FILE = STATE_DIR / "prints.json"
PIN_FILE = STATE_DIR / "pin"
AUTO_FILE = STATE_DIR / "auto_unlock"
LOCK_FILE = Path("/run/w737-fp.lock")
ENROLL_PROGRESS = Path("/run/w737-fp-enroll.json")

EGISTZ_XFER_IOC = 0x40184501
EGISTZ_RELOAD_IOC = 0x4502

EGISTZ_MAX_REQ = 0x2000
EGISTZ_MAX_RSP = 0x1000
EGISTZ_CAPTURE_ID_LEN = 0x30
EGISTZ_RECORD_LEN = 0x28
EGISTZ_IDENTITY_LEN = 16

EGISTZ_DB_GUID = bytes([
    0xEF, 0x22, 0xC0, 0xAA, 0xC0, 0xE3, 0xBA, 0x45,
    0x87, 0x15, 0x66, 0xF9, 0x51, 0x65, 0x00, 0xCA,
])
APP_IDENTITY = bytes([
    0x45, 0x67, 0x69, 0x73, 0x54, 0x7A, 0x2D, 0x45,
    0x54, 0x35, 0x31, 0x30, 0x2D, 0x57, 0x42, 0x46,
])

CMD_QUERY_INFO = 0x0000
CMD_LAST_ERROR = 0x0001
CMD_SENSOR_IDLE = 0x10004
CMD_SENSOR_DETECT_OFF = 0x10006
CMD_SENSOR_CAPTURE_ON = 0x10007
CMD_SENSOR_CAPTURE_OFF = 0x10008
CMD_ALGO_ACCEPT_SAMPLE = 0x20002
CMD_ALGO_ENROLL_BEGIN = 0x20003
CMD_ALGO_ENROLL_UPDATE = 0x20004
CMD_ALGO_ENROLL_END = 0x20006
CMD_ALGO_IDENTIFY = 0x20008
CMD_DB_CREATE = 0x30005
CMD_DB_OPEN = 0x30006
CMD_DB_DELETE = 0x30008
CMD_DB_DELETE_RECORD = 0x30009


def _u16(b: bytes, off: int) -> int:
    return struct.unpack_from("<H", b, off)[0]


def _u32(b: bytes, off: int) -> int:
    return struct.unpack_from("<I", b, off)[0]


def build_cmd_pkt(cmd: int, payload: bytes = b"") -> bytearray:
    req_len = max(12, 8 + len(payload))
    if req_len > EGISTZ_MAX_REQ:
        raise ValueError("egisfp request too large")
    pkt = bytearray(req_len)
    struct.pack_into("<II", pkt, 0, req_len, cmd)
    if payload:
        pkt[8:8 + len(payload)] = payload
    return pkt


def build_accept_pkt(capture_id: bytes) -> bytearray:
    if len(capture_id) != EGISTZ_CAPTURE_ID_LEN:
        raise ValueError("invalid capture_id length")
    off = 0x10
    pkt = bytearray(off + EGISTZ_CAPTURE_ID_LEN)
    struct.pack_into("<IIHH", pkt, 0, len(pkt), CMD_ALGO_ACCEPT_SAMPLE, EGISTZ_CAPTURE_ID_LEN, off)
    pkt[off:off + EGISTZ_CAPTURE_ID_LEN] = capture_id
    return pkt


def build_enroll_end_pkt(identity: bytes) -> bytearray:
    if len(identity) != EGISTZ_IDENTITY_LEN:
        raise ValueError("invalid identity length")
    appid_off = 0x20
    off = 0x30
    pkt = bytearray(off + EGISTZ_IDENTITY_LEN)
    struct.pack_into(
        "<IIIHHHHI",
        pkt,
        0,
        len(pkt),
        CMD_ALGO_ENROLL_END,
        1,
        EGISTZ_IDENTITY_LEN,
        appid_off,
        EGISTZ_IDENTITY_LEN,
        off,
        0,
    )
    pkt[appid_off:appid_off + EGISTZ_IDENTITY_LEN] = APP_IDENTITY
    pkt[off:off + EGISTZ_IDENTITY_LEN] = identity
    return pkt


def build_identify_pkt() -> bytearray:
    pkt = bytearray(0x18)
    struct.pack_into("<II", pkt, 0, 0x18, CMD_ALGO_IDENTIFY)
    struct.pack_into("<I", pkt, 0x14, 0)
    return pkt


def build_delete_record_pkt(identity: bytes) -> bytearray:
    if len(identity) != EGISTZ_IDENTITY_LEN:
        raise ValueError("invalid identity length")
    off = 0x18
    pkt = bytearray(off + EGISTZ_IDENTITY_LEN)
    struct.pack_into("<IIHHI", pkt, 0, len(pkt), CMD_DB_DELETE_RECORD, EGISTZ_IDENTITY_LEN, off, 0)
    pkt[off:off + EGISTZ_IDENTITY_LEN] = identity
    return pkt


class FileLock:
    def __init__(self, blocking: bool = True) -> None:
        self.blocking = blocking
        self.fd: int | None = None

    def __enter__(self) -> bool:
        self.fd = os.open(LOCK_FILE, os.O_CREAT | os.O_RDWR, 0o600)
        flags = fcntl.LOCK_EX | (0 if self.blocking else fcntl.LOCK_NB)
        try:
            fcntl.flock(self.fd, flags)
            return True
        except BlockingIOError:
            os.close(self.fd)
            self.fd = None
            return False

    def __exit__(self, *_args: object) -> None:
        if self.fd is not None:
            try:
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            finally:
                os.close(self.fd)
                self.fd = None


class EgisTzDevice:
    def __init__(self, dev_path: str = DEV_EGIS) -> None:
        self.dev_path = dev_path
        self.fd: int | None = None

    def open(self) -> None:
        self.fd = os.open(self.dev_path, os.O_RDWR)

    def close(self) -> None:
        if self.fd is not None:
            try:
                self.xfer_raw(build_cmd_pkt(CMD_SENSOR_CAPTURE_OFF), rsp_len=64)
                self.xfer_raw(build_cmd_pkt(CMD_SENSOR_IDLE), rsp_len=64)
            except Exception:
                pass
            os.close(self.fd)
            self.fd = None

    def __enter__(self) -> "EgisTzDevice":
        self.open()
        return self

    def __exit__(self, *_args: object) -> None:
        self.close()

    def xfer_raw(self, req_pkt: bytearray, rsp_len: int = EGISTZ_MAX_RSP) -> bytes:
        assert self.fd is not None
        req_arr = (ctypes.c_uint8 * len(req_pkt)).from_buffer(req_pkt)
        rsp_arr = (ctypes.c_uint8 * rsp_len)()
        arg = struct.pack("<QQII", ctypes.addressof(req_arr), ctypes.addressof(rsp_arr), len(req_pkt), rsp_len)
        fcntl.ioctl(self.fd, EGISTZ_XFER_IOC, arg)
        return bytes(rsp_arr)

    def cmd(self, code: int, payload: bytes = b"", rsp_len: int = 64) -> tuple[int, bytes]:
        rsp = self.xfer_raw(build_cmd_pkt(code, payload), rsp_len=rsp_len)
        return _u32(rsp, 4), rsp

    def last_error(self) -> str:
        try:
            rsp = self.xfer_raw(build_cmd_pkt(CMD_LAST_ERROR), rsp_len=EGISTZ_MAX_RSP)
            raw = rsp[0x14:]
            end = raw.find(b"\x00")
            return (raw[:end] if end >= 0 else raw).decode("utf-8", errors="ignore")
        except Exception:
            return ""

    def db_open(self, create: bool = True) -> None:
        if create:
            for _ in range(2):
                self.cmd(CMD_DB_CREATE, EGISTZ_DB_GUID, rsp_len=64)
        st, _ = self.cmd(CMD_DB_OPEN, EGISTZ_DB_GUID, rsp_len=64)
        if st != 0 and not create:
            for _ in range(2):
                self.cmd(CMD_DB_CREATE, EGISTZ_DB_GUID, rsp_len=64)
            st, _ = self.cmd(CMD_DB_OPEN, EGISTZ_DB_GUID, rsp_len=64)
        if st != 0:
            time.sleep(0.25)
            for _ in range(2):
                self.cmd(CMD_DB_CREATE, EGISTZ_DB_GUID, rsp_len=64)
            st, _ = self.cmd(CMD_DB_OPEN, EGISTZ_DB_GUID, rsp_len=64)
        if st != 0:
            raise RuntimeError(f"CMD_DB_OPEN failed (status={st}): {self.last_error()}")

    def capture_once(self) -> bytes | None:
        self.cmd(CMD_SENSOR_DETECT_OFF, rsp_len=64)
        st, rsp = self.cmd(CMD_SENSOR_CAPTURE_ON, rsp_len=EGISTZ_MAX_RSP)
        if st != 0:
            return None
        ln = _u16(rsp, 0x10)
        off = _u16(rsp, 0x12)
        if ln == EGISTZ_CAPTURE_ID_LEN and off + ln <= len(rsp):
            return rsp[off:off + ln]
        return None

    def capture_wait(self, timeout_s: float = 6.0) -> bytes | None:
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            cid = self.capture_once()
            if cid is not None:
                return cid
            time.sleep(0.1)
        return None

    def accept_sample(self, capture_id: bytes) -> bool:
        rsp = self.xfer_raw(build_accept_pkt(capture_id), rsp_len=EGISTZ_MAX_RSP)
        return _u32(rsp, 4) == 0

    def identify_record(self) -> bytes | None:
        rsp = self.xfer_raw(build_identify_pkt(), rsp_len=EGISTZ_MAX_RSP)
        if _u32(rsp, 4) != 0:
            return None
        ln = _u16(rsp, 0x18)
        off = _u16(rsp, 0x1A)
        if ln == EGISTZ_RECORD_LEN and off + ln <= len(rsp):
            return rsp[off:off + ln]
        return None


def load_prints() -> list[dict[str, str]]:
    if not PRINTS_FILE.is_file():
        return []
    try:
        data = json.loads(PRINTS_FILE.read_text(encoding="utf-8"))
        return data if isinstance(data, list) else []
    except Exception:
        return []


def save_prints(items: list[dict[str, str]]) -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    tmp = PRINTS_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(items, indent=2) + "\n", encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, PRINTS_FILE)


def get_auto_unlock() -> bool:
    if not AUTO_FILE.is_file():
        return True
    return AUTO_FILE.read_text(encoding="utf-8").strip() != "0"


def set_progress(active: bool, pct: int, frames: int, msg: str, ok: bool | None = None) -> None:
    data: dict[str, object] = {"active": active, "pct": pct, "frames": frames, "msg": msg}
    if ok is not None:
        data["ok"] = ok
    tmp = ENROLL_PROGRESS.with_suffix(".tmp")
    tmp.write_text(json.dumps(data) + "\n", encoding="utf-8")
    os.replace(tmp, ENROLL_PROGRESS)


def cmd_reload() -> dict[str, object]:
    with FileLock(blocking=True):
        fd = os.open(DEV_EGIS, os.O_RDWR)
        try:
            fcntl.ioctl(fd, EGISTZ_RELOAD_IOC)
        finally:
            os.close(fd)
        time.sleep(0.5)
        with EgisTzDevice() as dev:
            st, _ = dev.cmd(CMD_QUERY_INFO, rsp_len=64)
            last_exc: Exception | None = None
            for attempt in range(4):
                try:
                    dev.db_open(create=True)
                    last_exc = None
                    break
                except Exception as exc:
                    last_exc = exc
                    if attempt < 3:
                        time.sleep(0.4)
            if last_exc is not None:
                raise last_exc
        return {"ok": True, "reloaded": True, "query_status": st}


def cmd_probe() -> dict[str, object]:
    with FileLock(blocking=True):
        with EgisTzDevice() as dev:
            q_st, q_rsp = dev.cmd(CMD_QUERY_INFO, rsp_len=128)
            dev.db_open()
            return {
                "ok": q_st == 0,
                "device": DEV_EGIS,
                "query_status": q_st,
                "fw_present": Path("/lib/firmware/egisfp64.mbn").is_file(),
                "prints_count": len(load_prints()),
                "has_pin": PIN_FILE.is_file(),
                "auto_unlock": get_auto_unlock(),
                "info_hex": q_rsp[:32].hex(),
            }


def cmd_status() -> dict[str, object]:
    prints = load_prints()
    prog: dict[str, object] = {"active": False, "pct": 0, "frames": 0, "msg": ""}
    if ENROLL_PROGRESS.is_file():
        try:
            prog = json.loads(ENROLL_PROGRESS.read_text(encoding="utf-8"))
        except Exception:
            pass
    return {
        "ok": True,
        "ready": Path(DEV_EGIS).exists(),
        "prints": [{"id": p["id"], "name": p["name"], "created_at": p.get("created_at", "")} for p in prints],
        "has_pin": PIN_FILE.is_file(),
        "auto_unlock": get_auto_unlock(),
        "enroll": prog,
    }


def cmd_enroll(name: str) -> dict[str, object]:
    set_progress(True, 0, 0, "Đặt và nhấc ngón tay lên cảm biến liên tục...")
    with FileLock(blocking=True):
        try:
            with EgisTzDevice() as dev:
                dev.db_open()
                st, _ = dev.cmd(CMD_ALGO_ENROLL_BEGIN, rsp_len=64)
                if st != 0:
                    raise RuntimeError(f"ENROLL_BEGIN failed ({st}): {dev.last_error()}")

                done = False
                frames = 0
                deadline = time.monotonic() + 45.0
                while time.monotonic() < deadline and frames < 150:
                    cid = dev.capture_wait(timeout_s=min(2.0, max(0.2, deadline - time.monotonic())))
                    if cid is None:
                        continue
                    if not dev.accept_sample(cid):
                        time.sleep(0.05)
                        continue
                    ust, ursp = dev.cmd(CMD_ALGO_ENROLL_UPDATE, rsp_len=64)
                    if ust != 0:
                        raise RuntimeError(f"ENROLL_UPDATE failed ({ust}): {dev.last_error()}")
                    frames += 1
                    done = (_u32(ursp, 8) == 1)
                    pct = 100 if done else min(95, max(8, frames * 5))
                    set_progress(True, pct, frames, f"Đang quét mẫu ({frames}) — tiếp tục chạm & nhấc nhẹ ngón tay...")
                    if done:
                        break

                if not done:
                    set_progress(False, 0, frames, "Hết thời gian hoặc chưa đủ độ phủ vân tay", ok=False)
                    return {"ok": False, "error": "enrollment timed out"}

                identity = secrets.token_bytes(EGISTZ_IDENTITY_LEN)
                ersp = dev.xfer_raw(build_enroll_end_pkt(identity), rsp_len=EGISTZ_MAX_RSP)
                if _u32(ersp, 4) != 0:
                    set_progress(False, 0, frames, "Lỗi lưu mẫu vân tay vào TrustZone", ok=False)
                    return {"ok": False, "error": f"ENROLL_END failed ({_u32(ersp, 4)})"}
                ln = _u16(ersp, 8)
                roff = _u16(ersp, 10)
                if ln != EGISTZ_RECORD_LEN or roff + ln > len(ersp):
                    set_progress(False, 0, frames, "Phản hồi bản ghi vân tay không hợp lệ", ok=False)
                    return {"ok": False, "error": "invalid enroll record"}
                record = ersp[roff:roff + ln]

                items = load_prints()
                fp_id = identity.hex()
                items.append({
                    "id": fp_id,
                    "name": name or f"Ngón {len(items) + 1}",
                    "identity": identity.hex(),
                    "record": record.hex(),
                    "created_at": time.strftime("%Y-%m-%d %H:%M"),
                })
                save_prints(items)
                set_progress(False, 100, frames, "Đăng ký vân tay thành công!", ok=True)
                return {"ok": True, "id": fp_id, "name": items[-1]["name"], "frames": frames}
        except Exception as exc:
            set_progress(False, 0, 0, str(exc), ok=False)
            return {"ok": False, "error": str(exc)}


def cmd_verify(timeout_s: float = 10.0) -> dict[str, object]:
    items = load_prints()
    if not items:
        return {"ok": False, "error": "Chưa có vân tay nào được lưu"}
    with FileLock(blocking=True):
        with EgisTzDevice() as dev:
            dev.db_open()
            print("Đặt ngón tay lên cảm biến nguồn...", file=sys.stderr, flush=True)
            cid = dev.capture_wait(timeout_s=timeout_s)
            if cid is None:
                return {"ok": False, "matched": False, "error": "Không phát hiện ngón tay (hết giờ)"}
            if not dev.accept_sample(cid):
                return {"ok": False, "matched": False, "error": "Mẫu vân tay chưa rõ, thử đặt lại"}
            rec = dev.identify_record()
            if rec is None:
                return {"ok": False, "matched": False, "error": "Không khớp vân tay đã lưu"}
            rec_hex = rec.hex()
            hit = next((p for p in items if p.get("record") == rec_hex), None)
            if hit is None:
                return {"ok": False, "matched": False, "error": "Vân tay không có trong danh sách đã lưu"}
            return {"ok": True, "matched": True, "id": hit["id"], "name": hit["name"]}


def cmd_delete(target: str) -> dict[str, object]:
    items = load_prints()
    with FileLock(blocking=True):
        with EgisTzDevice() as dev:
            if target == "all":
                dev.cmd(CMD_DB_DELETE, EGISTZ_DB_GUID, rsp_len=64)
                dev.db_open()
                save_prints([])
                return {"ok": True, "deleted": "all"}
            dev.db_open()
            kept = []
            removed = 0
            for p in items:
                if p.get("id") == target:
                    ident = bytes.fromhex(p["identity"])
                    rsp = dev.xfer_raw(build_delete_record_pkt(ident), rsp_len=64)
                    st = _u32(rsp, 4)
                    if st not in (0, 8):
                        return {"ok": False, "error": f"DB_DELETE_RECORD failed ({st})"}
                    removed += 1
                else:
                    kept.append(p)
            save_prints(kept)
            return {"ok": removed > 0, "removed": removed}


def main() -> int:
    args = sys.argv[1:]
    cmd = args[0] if args else "status"
    try:
        if cmd == "reload":
            res = cmd_reload()
        elif cmd == "probe":
            res = cmd_probe()
        elif cmd == "status":
            res = cmd_status()
        elif cmd == "enroll":
            name = " ".join(args[1:]).strip() or f"Ngón {len(load_prints()) + 1}"
            res = cmd_enroll(name)
        elif cmd == "verify":
            res = cmd_verify()
        elif cmd == "delete" and len(args) >= 2:
            res = cmd_delete(args[1])
        elif cmd == "set-pin" and len(args) >= 2:
            STATE_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
            PIN_FILE.write_text(args[1].strip(), encoding="utf-8")
            os.chmod(PIN_FILE, 0o600)
            res = {"ok": True, "has_pin": True}
        elif cmd == "clear-pin":
            PIN_FILE.unlink(missing_ok=True)
            res = {"ok": True, "has_pin": False}
        elif cmd == "auto-unlock" and len(args) >= 2:
            STATE_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
            val = "1" if args[1].lower() in ("1", "on", "true") else "0"
            AUTO_FILE.write_text(val + "\n", encoding="utf-8")
            res = {"ok": True, "auto_unlock": val == "1"}
        else:
            res = {"ok": False, "error": "usage: w737-fp-ctl [reload|probe|status|enroll [name]|verify|delete <id|all>|set-pin <pin>|clear-pin|auto-unlock on|off]"}
    except Exception as exc:
        res = {"ok": False, "error": str(exc)}
    print(json.dumps(res, ensure_ascii=False))
    return 0 if res.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
FPCTL
chmod +x /usr/local/sbin/w737-fp-ctl

cat << 'FPUNLOCKD' > /usr/local/sbin/w737-fp-unlockd
#!/usr/bin/env python3
"""Wake AMOLED + unlock Android lockscreen via Egis ET510 TrustZone fingerprint."""
import fcntl
import json
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import time

import importlib.machinery
import importlib.util

_CTL_PATH = "/usr/local/sbin/w737-fp-ctl"
_LOADER = importlib.machinery.SourceFileLoader("w737_fp_ctl", _CTL_PATH)
_SPEC = importlib.util.spec_from_file_location("w737_fp_ctl", _CTL_PATH, loader=_LOADER)
assert _SPEC is not None and _SPEC.loader is not None
fpctl = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(fpctl)

BRIGHTNESS_SAVE = Path("/run/w737-saved-brightness")
_SHUTDOWN = False


def _find_bl() -> Path | None:
    base = Path("/sys/class/backlight")
    if not base.is_dir():
        return None
    entries = sorted(base.iterdir())
    return next((e for e in entries if e.name in ("w737_bl", "backlight")), entries[0] if entries else None)


def _is_screen_off() -> bool:
    bl = _find_bl()
    if bl is None:
        return False
    pwr = bl / "bl_power"
    if pwr.exists():
        try:
            if int(pwr.read_text(encoding="utf-8").strip()) != 0:
                return True
        except (OSError, ValueError):
            pass
    try:
        return int((bl / "brightness").read_text(encoding="utf-8").strip()) == 0
    except (OSError, ValueError):
        return False


def _is_keyguard_showing() -> bool:
    try:
        r = subprocess.run(
            ["waydroid", "shell", "--", "dumpsys", "window", "policy"],
            capture_output=True,
            text=True,
            timeout=4,
            check=False,
        )
        out = r.stdout
        return ("isKeyguardShowing=true" in out) or ("showing=true" in out) or ("mDreamingLockscreen=true" in out)
    except Exception:
        return False


def _wake_and_unlock() -> None:
    bl = _find_bl()
    if bl is not None and _is_screen_off():
        pwr = bl / "bl_power"
        if pwr.exists():
            try:
                pwr.write_text("0\n", encoding="utf-8")
            except OSError:
                pass
        try:
            mx = int((bl / "max_brightness").read_text(encoding="utf-8").strip())
        except (OSError, ValueError):
            mx = 255
        target = max(1, round(mx * 0.45))
        if BRIGHTNESS_SAVE.is_file():
            try:
                saved = int(BRIGHTNESS_SAVE.read_text(encoding="utf-8").strip())
                target = max(saved, max(1, round(mx * 0.10)))
            except ValueError:
                pass
        try:
            (bl / "brightness").write_text(f"{min(mx, target)}\n", encoding="utf-8")
        except OSError:
            pass

    cmd = "input keyevent 224; wm dismiss-keyguard; input keyevent 82"
    if fpctl.PIN_FILE.is_file():
        pin = fpctl.PIN_FILE.read_text(encoding="utf-8").strip()
        if pin:
            cmd += f"; sleep 0.35; input text {shlex.quote(pin)}; input keyevent 66"
    try:
        subprocess.run(["waydroid", "shell", "--", "sh", "-c", cmd], capture_output=True, timeout=6, check=False)
    except Exception:
        pass


def main() -> int:
    print("w737-fp-unlockd: started", flush=True)
    def _on_sig(_s: int, _f: object) -> None:
        global _SHUTDOWN
        _SHUTDOWN = True

    signal.signal(signal.SIGTERM, _on_sig)
    signal.signal(signal.SIGINT, _on_sig)

    last_kg_check = 0.0
    kg_cached = False
    db_opened = False

    while not _SHUTDOWN:
        if not Path(fpctl.DEV_EGIS).exists():
            db_opened = False
            time.sleep(2.0)
            continue

        items = fpctl.load_prints()
        if not items or not fpctl.get_auto_unlock():
            db_opened = False
            time.sleep(1.5)
            continue

        screen_off = _is_screen_off()
        now = time.monotonic()
        if not screen_off and (now - last_kg_check) >= 2.0:
            last_kg_check = now
            kg_cached = _is_keyguard_showing()

        if not screen_off and not kg_cached:
            db_opened = False
            time.sleep(1.0)
            continue

        matched = False
        matched_name = ""
        with fpctl.FileLock(blocking=False) as got:
            if not got:
                time.sleep(0.4)
                continue
            try:
                with fpctl.EgisTzDevice() as dev:
                    if not db_opened:
                        dev.db_open(create=False)
                        db_opened = True
                    cid = dev.capture_once()
                    if cid is not None and dev.accept_sample(cid):
                        rec = dev.identify_record()
                        if rec is not None:
                            rec_hex = rec.hex()
                            hit = next((p for p in items if p.get("record") == rec_hex), None)
                            if hit is not None:
                                matched = True
                                matched_name = str(hit.get("name", "") or "fingerprint")
            except Exception as exc:
                print(f"w737-fp-unlockd: sensor error: {exc}", flush=True)
                db_opened = False
                time.sleep(1.5)
                continue

        if matched:
            print(f"w737-fp-unlockd: matched '{matched_name}', unlocking", flush=True)
            _wake_and_unlock()
            kg_cached = False
            db_opened = False
            last_kg_check = time.monotonic()
            time.sleep(1.5)
        else:
            time.sleep(0.30)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
FPUNLOCKD
chmod +x /usr/local/sbin/w737-fp-unlockd

cat << 'FPUNLOCKSVC' > /etc/systemd/system/w737-fp-unlockd.service
[Unit]
Description=W737 Egis ET510 Hardware Fingerprint Wake & Lockscreen Unlock Daemon
After=w737-fp-init.service waydroid-container.service

[Service]
Type=simple
ExecStart=/usr/local/sbin/w737-fp-unlockd
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
FPUNLOCKSVC

if [[ -f /usr/local/sbin/w737-device-control ]]; then
  python3 - << 'FPPATCH'
from pathlib import Path

p = Path("/usr/local/sbin/w737-device-control")
src = p.read_text(encoding="utf-8")
changed = False

fp_helpers = (
    'FP_CTL = "/usr/local/sbin/w737-fp-ctl"\n\n\n'
    'def get_fp_status() -> dict[str, object]:\n'
    '    rc, out, _ = run_cmd([FP_CTL, "status"], timeout=4)\n'
    '    if rc == 0 and out.strip():\n'
    '        try:\n'
    '            return json.loads(out)\n'
    '        except Exception:\n'
    '            pass\n'
    '    return {"ready": False, "prints": [], "has_pin": False, "auto_unlock": True, "enroll": {"active": False}}\n\n\n'
    'def fp_action(action: str, body: dict) -> dict[str, object]:\n'
    '    if action == "enroll":\n'
    '        name = str(body.get("name", "")).strip() or "Ngón tay"\n'
    '        subprocess.Popen([FP_CTL, "enroll", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)\n'
    '        return {"ok": True, "started": True}\n'
    '    if action == "verify":\n'
    '        rc, out, err = run_cmd([FP_CTL, "verify"], timeout=14)\n'
    '    elif action == "delete":\n'
    '        rc, out, err = run_cmd([FP_CTL, "delete", str(body.get("id", "all"))], timeout=6)\n'
    '    elif action == "set_pin":\n'
    '        pin = str(body.get("pin", "")).strip()\n'
    '        cmd = [FP_CTL, "set-pin", pin] if pin else [FP_CTL, "clear-pin"]\n'
    '        rc, out, err = run_cmd(cmd, timeout=5)\n'
    '    elif action == "auto_unlock":\n'
    '        rc, out, err = run_cmd([FP_CTL, "auto-unlock", "on" if body.get("enabled", True) else "off"], timeout=5)\n'
    '    else:\n'
    '        return {"ok": False, "error": f"unknown fp action: {action}"}\n'
    '    if out.strip():\n'
    '        try:\n'
    '            return json.loads(out)\n'
    '        except Exception:\n'
    '            pass\n'
    '    return {"ok": rc == 0, "error": err}\n\n\n'
)

anchor_fn = 'def get_battery() -> dict[str, object]:'
if anchor_fn not in src:
    raise RuntimeError(f"FPPATCH anchor missing: {anchor_fn}")

if "def get_fp_status(" not in src:
    src = src.replace(anchor_fn, fp_helpers + anchor_fn, 1)
    changed = True

if '"fp": get_fp_status()' not in src:
    replacements = [
        (
            '                "brightness": get_brightness_pct(),',
            '                "brightness": get_brightness_pct(),\n                "fp": get_fp_status(),',
        ),
        (
            '        else:\n            self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": "not found"})',
            '        elif path == "/api/fp":\n'
            '            self._send_json(HTTPStatus.OK, {"ok": True, **get_fp_status()})\n'
            '        else:\n'
            '            self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": "not found"})',
        ),
        (
            '        elif path == "/api/power":',
            '        elif path == "/api/fp":\n'
            '            act = str(body.get("action", "")).strip()\n'
            '            res = fp_action(act, body)\n'
            '            self._send_json(HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_REQUEST, res)\n'
            '        elif path == "/api/power":',
        ),
        (
            '    <div class="card">\n      <h2><span>Bluetooth</span>',
            '    <div class="card">\n'
            '      <h2><span>Vân tay (Egis ET510)</span><span class="sub" id="fpStatus">...</span></h2>\n'
            '      <div class="sub">Đăng ký vân tay TrustZone để đánh thức & mở khóa màn hình Android tức thì.</div>\n'
            '      <div class="row">\n'
            '        <button class="pri" onclick="fpEnroll()">Thêm vân tay</button>\n'
            '        <button onclick="fpVerify()">Thử khớp</button>\n'
            '        <button class="dang" onclick="fpDeleteAll()">Xóa hết</button>\n'
            '      </div>\n'
            '      <div class="row">\n'
            '        <button id="fpAutoBtn" onclick="fpToggleAuto()">Mở khóa: Bật</button>\n'
            '        <button onclick="fpSetPin()">Đặt/Xóa PIN mở khóa</button>\n'
            '      </div>\n'
            '      <div class="list" id="fpList"></div>\n'
            '    </div>\n\n'
            '    <div class="card">\n      <h2><span>Bluetooth</span>',
        ),
        (
            '  btPowered = !!s.bluetooth.powered;',
            '  btPowered = !!s.bluetooth.powered;\n  if (s.fp) renderFp(s.fp);',
        ),
        (
            'async function pwr(action) {',
            'let fpAutoUnlock = true;\n'
            'let fpPollTimer = null;\n\n'
            'function renderFp(fp) {\n'
            '  fpAutoUnlock = fp.auto_unlock !== false;\n'
            '  const btn = document.getElementById("fpAutoBtn");\n'
            '  if (btn) btn.textContent = fpAutoUnlock ? "Mở khóa: Bật" : "Mở khóa: Tắt";\n'
            '  const st = document.getElementById("fpStatus");\n'
            '  const en = fp.enroll || {};\n'
            '  if (st) {\n'
            '    if (!fp.ready) st.textContent = "Chưa sẵn sàng";\n'
            '    else if (en.active) st.textContent = (en.msg || "Đang quét...") + " (" + (en.pct || 0) + "%)";\n'
            '    else st.textContent = (fp.prints || []).length + " ngón đã lưu" + (fp.has_pin ? " • Có PIN" : "");\n'
            '  }\n'
            '  const list = document.getElementById("fpList");\n'
            '  if (list) {\n'
            '    list.innerHTML = "";\n'
            '    (fp.prints || []).forEach(p => {\n'
            '      const d = document.createElement("div");\n'
            '      d.className = "item";\n'
            '      d.innerHTML = `<div><div>${p.name}</div><div class="sub">${p.created_at || ""}</div></div>`;\n'
            '      const b = document.createElement("button");\n'
            '      b.className = "dang"; b.textContent = "Xóa";\n'
            '      b.onclick = async () => { await api("/api/fp", "POST", { action: "delete", id: p.id }); refreshStatus(); };\n'
            '      d.appendChild(b);\n'
            '      list.appendChild(d);\n'
            '    });\n'
            '  }\n'
            '}\n\n'
            'async function fpEnroll() {\n'
            '  const name = prompt("Đặt tên cho ngón tay:", "Ngón trỏ phải");\n'
            '  if (name === null) return;\n'
            '  await api("/api/fp", "POST", { action: "enroll", name });\n'
            '  clearInterval(fpPollTimer);\n'
            '  fpPollTimer = setInterval(async () => {\n'
            '    const fp = await api("/api/fp");\n'
            '    renderFp(fp);\n'
            '    if (!fp.enroll || !fp.enroll.active) {\n'
            '      clearInterval(fpPollTimer);\n'
            '      if (fp.enroll && fp.enroll.msg) alert(fp.enroll.msg);\n'
            '      refreshStatus();\n'
            '    }\n'
            '  }, 600);\n'
            '}\n\n'
            'async function fpVerify() {\n'
            '  const st = document.getElementById("fpStatus");\n'
            '  if (st) st.textContent = "Chạm ngón tay lên cảm biến nguồn...";\n'
            '  const r = await api("/api/fp", "POST", { action: "verify" });\n'
            '  alert(r.matched ? ("Khớp: " + r.name) : (r.error || "Không khớp"));\n'
            '  refreshStatus();\n'
            '}\n\n'
            'async function fpDeleteAll() {\n'
            '  if (!confirm("Xóa toàn bộ vân tay đã lưu?")) return;\n'
            '  await api("/api/fp", "POST", { action: "delete", id: "all" });\n'
            '  refreshStatus();\n'
            '}\n\n'
            'async function fpToggleAuto() {\n'
            '  await api("/api/fp", "POST", { action: "auto_unlock", enabled: !fpAutoUnlock });\n'
            '  refreshStatus();\n'
            '}\n\n'
            'async function fpSetPin() {\n'
            '  const pin = prompt("Nhập PIN mở khóa Android (để trống nếu muốn xóa PIN):", "");\n'
            '  if (pin === null) return;\n'
            '  await api("/api/fp", "POST", { action: "set_pin", pin });\n'
            '  refreshStatus();\n'
            '}\n\n'
            'async function pwr(action) {',
        ),
    ]
    missing = [old for old, _ in replacements if old not in src]
    if missing:
        raise RuntimeError(f"FPPATCH target(s) missing: {missing}")
    for old, new in replacements:
        src = src.replace(old, new, 1)
    changed = True

if changed:
    p.write_text(src, encoding="utf-8", newline="\n")
    print("Patched w737-device-control with Egis ET510 Fingerprint controls")
FPPATCH
fi

echo "=== [5/5] Enabling services & probing Egisfp64 TrustZone TA ==="
systemctl daemon-reload
systemctl enable qsee-supplicant-egis.service w737-fp-init.service w737-fp-unlockd.service
systemctl restart qsee-supplicant-egis.service
sleep 1
systemctl restart w737-fp-init.service || true
systemctl restart w737-fp-unlockd.service || true
sleep 1
if systemctl is-enabled --quiet w737-device-control.service 2>/dev/null; then
  systemctl restart w737-device-control.service || true
fi

echo "--- Service Status ---"
systemctl is-active qsee-supplicant-egis.service w737-fp-init.service w737-fp-unlockd.service || true

echo "--- Probe Result ---"
/usr/local/sbin/w737-fp-ctl probe || true

echo ""
echo "Egis ET510 Fingerprint stack ready!"
echo "- Enroll your finger in W737 Control (http://192.168.240.1:8737 -> Van tay) or via SSH:"
echo "  sudo /usr/local/sbin/w737-fp-ctl enroll \"Ngon tro phai\""
