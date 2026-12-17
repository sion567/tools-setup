@echo off
REM 启动 WSL Debian 测试机（SSH 于 2222 端口）并保持存活
REM 用法：双击运行，保持窗口不关；GUI 里添加机器 127.0.0.1:2222 用户 dev 密码 dev123456
echo 正在启动 WSL 测试机（保持本窗口开启）...
wsl -d Debian -u root -- bash -c "mkdir -p /run/sshd; systemctl restart ssh 2>/dev/null || /usr/sbin/sshd; echo 'WSL 测试机就绪: 127.0.0.1:2222 (dev/dev123456, sudo 同密码)'; sleep infinity"
