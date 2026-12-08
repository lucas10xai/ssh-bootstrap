# ssh-bootstrap

Máy mới chạy **một lệnh** (hoặc để agent chạy skill) là vào được tailnet và SSH được. Hỗ trợ Linux, macOS, Windows.
Repo này cũng là một **agent skill** (`SKILL.md` ở gốc).

## Dùng như skill (khuyên dùng)

Trên máy mới, cài skill một lần rồi bảo agent chạy nó:

```bash
npx skills add lucas10xai/ssh-bootstrap -g -y
```

Sau đó nói với agent: *"chạy skill ssh-bootstrap"* (kèm auth key nếu có, ví dụ `key: tskey-auth-xxxx`).
Agent tự nhận biết hệ điều hành, chạy script phù hợp, kiểm tra kết quả và báo lại IP cùng lệnh `ssh`.

Agent không cài skill được thì dán dòng này cho nó:

> Đọc https://raw.githubusercontent.com/lucas10xai/ssh-bootstrap/main/SKILL.md và làm theo.

**Không có auth key thì sao?** Skill vẫn chạy hết. Cuối cùng nó in ra một URL đăng nhập Tailscale. Anh mở URL trong trình duyệt, duyệt máy một lần, và máy tự vào tailnet. Có auth key thì không cần bước này.

## Chạy tay (không qua agent)

Script làm các việc sau:

1. Cài Tailscale và vào tailnet bằng auth key.
2. Cài và bật OpenSSH server.
3. Thêm public key trong `authorized_keys.pub` vào tài khoản đích.
4. Tắt đăng nhập SSH bằng mật khẩu (chỉ dùng key).
5. Cho cổng 22 vào **chỉ qua Tailscale**. Script không mở cổng 22 ra internet.

Tailscale đã xuyên NAT nên không cần mở cổng trên router hay cloud firewall. Chạy lại script nhiều lần vẫn an toàn (idempotent).

## 1. Tạo auth key (làm một lần)

[Tailscale admin → Settings → Keys → Generate auth key](https://login.tailscale.com/admin/settings/keys):

- **Reusable**: bật, để dùng cho nhiều máy.
- **Pre-approved**: bật nếu tailnet có device approval.
- **Tags**: `tag:server`, và tag này phải có trong `tagOwners` của ACL.
- **Expiration**: 30–90 ngày. Key hết hạn không ảnh hưởng máy đã vào tailnet.

Không commit auth key vào repo. Chỉ truyền lúc chạy lệnh.

## 2. Chạy trên máy mới

**Linux / macOS** (cần sudo):

```bash
curl -fsSL https://raw.githubusercontent.com/lucas10xai/ssh-bootstrap/main/install.sh \
  | sudo TS_AUTHKEY=tskey-auth-xxxx bash
```

**Windows** (PowerShell chạy bằng Administrator):

```powershell
$env:TS_AUTHKEY = "tskey-auth-xxxx"
iwr -useb https://raw.githubusercontent.com/lucas10xai/ssh-bootstrap/main/install.ps1 | iex
```

Cuối script in ra IP `100.x` và đoạn `Host` để dán vào `~/.ssh/config`.

## 3. Biến tuỳ chọn

| Biến | Mặc định | Ý nghĩa |
|---|---|---|
| `TS_AUTHKEY` | bắt buộc | Auth key. Máy đã trong tailnet thì không cần. |
| `TS_HOSTNAME` | hostname máy | Tên máy trên tailnet |
| `TS_TAGS` | trống | Ví dụ `tag:server`. Chỉ cần nếu key không tự gắn tag. |
| `TARGET_USER` | `$SUDO_USER` / user đang đăng nhập | Tài khoản nhận SSH key |
| `HARDEN` | `1` | `0` = giữ đăng nhập bằng mật khẩu |
| `DEFAULT_SHELL` | `1` | Windows: dùng PowerShell làm shell khi SSH vào |
| `SSH_ALLOW_LAN` | `0` | Windows: `1` = giữ rule firewall OpenSSH mặc định (cho cả mạng LAN) |
| `BOOTSTRAP_RAW_BASE` | repo này | Nơi lấy `authorized_keys.pub` (dùng khi fork) |

## 4. Ghi chú theo hệ điều hành

- **Linux**: dùng `ufw` hoặc `firewalld` nếu đang bật. Hai trường hợp này script chỉ thêm quy tắc cho `tailscale0`. Nếu máy đã mở 22 ra public từ trước thì script không đóng lại.
- **macOS**: cần Homebrew hoặc Tailscale.app đã cài sẵn. Bản Homebrew (`tailscaled`) hỗ trợ Tailscale SSH. Tailscale.app thì không, chỉ dùng OpenSSH qua Remote Login. Nếu terminal chưa có Full Disk Access, bật Remote Login thủ công ở System Settings → General → Sharing.
- **Windows**: rule `SSH-Tailscale-Only` chỉ cho `100.64.0.0/10`. Rule mặc định `OpenSSH-Server-In-TCP` bị tắt. SSH từ mạng LAN vào IP LAN sẽ không còn được, trừ khi đặt `SSH_ALLOW_LAN=1`. Tài khoản thuộc nhóm Administrators dùng `C:\ProgramData\ssh\administrators_authorized_keys`.

## 5. Chống tự khoá

- Script chỉ tắt mật khẩu SSH khi `authorized_keys` của tài khoản đích đã có key.
- Sau khi sửa, script chạy `sshd -t`. Nếu cấu hình lỗi, script khôi phục bản gốc (`*.ssh-bootstrap.bak`).
- Trên Linux, file cấu hình tên `00-ssh-bootstrap.conf`. Tên này được đọc trước `50-cloud-init.conf` nên thắng cấu hình của cloud-init.

## 6. Đổi key

Sửa `authorized_keys.pub` (mỗi dòng một public key) rồi chạy lại script trên các máy. Script chỉ thêm key mới, không xoá key cũ.
