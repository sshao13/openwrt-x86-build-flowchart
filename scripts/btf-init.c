/*
 * 运行期 BTF 探针：作为 initramfs 的 /init 在刚编出的 bzImage 上运行。
 * 挂载 sysfs 后读取 /sys/kernel/btf/vmlinux，检查存在、非空且前两字节是 BTF 魔数 0xEB9F，
 * 打印结果到串口控制台后直接关机。由 scripts/assert-runtime-btf.sh 编译并打包进 initramfs。
 */
#include <errno.h>
#include <fcntl.h>
#include <linux/reboot.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

static void power_off(void)
{
	syscall(SYS_reboot, LINUX_REBOOT_MAGIC1, LINUX_REBOOT_MAGIC2,
		LINUX_REBOOT_CMD_POWER_OFF, NULL);
	for (;;)
		pause();
}

int main(void)
{
	setvbuf(stdout, NULL, _IONBF, 0);

	if (mount("sysfs", "/sys", "sysfs", 0, NULL) != 0)
		printf("X86WRT_RUNTIME_BTF_MOUNT_FAIL errno=%d (%s)\n", errno,
		       strerror(errno));

	int fd = open("/sys/kernel/btf/vmlinux", O_RDONLY);
	if (fd < 0) {
		printf("X86WRT_RUNTIME_BTF_MISSING errno=%d (%s)\n", errno,
		       strerror(errno));
		power_off();
	}

	struct stat st;
	unsigned char magic[2] = {0, 0};
	if (fstat(fd, &st) != 0)
		st.st_size = -1;
	ssize_t n = read(fd, magic, 2);

	printf("X86WRT_RUNTIME_BTF size=%lld magic=%02x%02x read=%zd\n",
	       (long long)st.st_size, magic[0], magic[1], n);

	if (n == 2 && magic[0] == 0x9f && magic[1] == 0xeb && st.st_size > 0)
		printf("X86WRT_RUNTIME_BTF_OK\n");
	else
		printf("X86WRT_RUNTIME_BTF_BAD\n");

	power_off();
	return 0;
}
