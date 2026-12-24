# ISO Boot USB Writer

Công cụ PowerShell cho Windows để tạo USB khởi động từ file ISO cục bộ. Công cụ hỗ trợ ghi ảnh đĩa nguyên khối cho bộ cài như Proxmox, Debian và Ubuntu, đồng thời có chế độ riêng để tạo USB cài Windows hoặc khởi động WinPE.

> **Cảnh báo mất dữ liệu:** Sau khi bạn xác nhận, công cụ sẽ xóa các phân vùng trên ổ đích. Hãy sao lưu dữ liệu và đối chiếu số Disk, hãng, model, serial, dung lượng và ký tự ổ trước khi tiếp tục. Giữ nguyên kết nối ổ đích cho đến khi công cụ hoàn tất.

## Các file trong thư mục

| File | Công dụng |
| --- | --- |
| `ISO-Boot-USB.cmd` | File khởi chạy bằng nhấp đúp. Để cùng thư mục với script `.ps1`. |
| `ISO-Boot-USB.ps1` | Công cụ chính với menu tiếng Việt và ba chế độ tạo USB. |

## Tính năng

| Chế độ | Cách hoạt động |
| --- | --- |
| **1. Raw/DD** | Ghi ảnh ISO nguyên khối lên thiết bị vật lý. Hiển thị tiến độ ghi và đọc lại toàn bộ độ dài ảnh để so sánh SHA-256 với file nguồn. Dành cho ISO hybrid hoặc ISO được nhà phát hành chỉ định ghi bằng DD. |
| **2. USB cài Windows** | Mount ISO ở chế độ chỉ đọc, tạo một phân vùng MBR/FAT32 rồi chép các file cài đặt. Hỗ trợ bộ cài chứa `sources\install.wim`, `install.esd` hoặc `install.swm` nếu từng file vừa FAT32. Tự chia `install.wim` quá lớn bằng DISM. |
| **3. USB khởi động WinPE** | Dùng ISO WinPE có cấu trúc chuẩn, bao gồm `sources\boot.wim` và trình khởi động hợp lệ. Tạo một phân vùng MBR/FAT32 rồi chép và xác minh các file. |

Công cụ hiển thị thông tin ổ đĩa mà Windows và thiết bị cung cấp, bao gồm hãng, model, serial, dung lượng và các phân vùng. `BusType` giữ nguyên kiểu giao tiếp Windows báo cáo, ví dụ `USB`, `SATA` hoặc `NVMe`. `MediaType` giữ nguyên loại lưu trữ Windows Storage báo cáo, ví dụ `HDD`, `SSD` hoặc `Unspecified`. Cột `Removable` hiển thị `Có` khi `Win32_DiskDrive.MediaType` báo `Removable Media`, `Không` khi báo `Fixed hard disk media` và `Chưa rõ` cho các trường hợp còn lại. Ví dụ, USB Innostor hiển thị `BusType = USB`, `MediaType = SSD`, `Removable = Có`. [Thuộc tính ổ đĩa Windows](https://learn.microsoft.com/en-us/windows-hardware/drivers/storage/msft-disk), [Thông tin phương tiện lưu trữ Win32](https://learn.microsoft.com/en-us/windows/win32/cimwin32prov/win32-diskdrive)

Cột `Manufacturer` ưu tiên trường hãng do Windows cung cấp. Nếu trường này trống hoặc chứa nhãn chung, công cụ chỉ lấy tên hãng ở đầu chuỗi model khi tên đó khớp danh sách `brandPrefix`. Ví dụ, `SK hynix PC601` hiển thị `SK hynix`. Model chỉ có mã sản phẩm như `ST2000DM008-2UB102` hiển thị `-` nếu Windows chưa cung cấp hãng. Với cửa sổ hẹp, xem model đầy đủ trong phần chi tiết sau khi chọn ổ.

Ổ khởi động hoặc ổ hệ thống Windows, ổ chứa ISO nguồn, ổ chứa script và ổ chỉ đọc hoặc offline sẽ bị chặn. Công cụ đối chiếu lại định danh thiết bị trước khi ghi.

USB flash được nhận diện từ kiểu kết nối, thông tin tháo rời và model thiết bị yêu cầu một lần xác nhận `yes/no`. Quy tắc xác nhận cũng áp dụng khi Windows Storage báo `SSD` cho USB flash. HDD/SSD cố định và thiết bị chưa xác định rõ loại lưu trữ có thêm cảnh báo màu đỏ và yêu cầu xác nhận lần hai. Công cụ tính SHA-256 của ISO và cho phép nhập checksum chính thức trước khi chọn ổ đích. Sau khi xác minh ổ đích, công cụ yêu cầu Windows eject thiết bị USB. Nếu Windows từ chối, công cụ sẽ báo để bạn dùng **Safely Remove Hardware**.

### Chia `install.wim`

FAT32 chứa tối đa **4 GiB trừ 1 byte cho mỗi file**. Khi `sources\install.wim` vượt giới hạn này, công cụ dùng DISM để tạo `sources\install.swm`, `sources\install2.swm` và các phần tiếp theo, với kích thước mục tiêu 3.800 MB mỗi phần. Các phần được tạo và kiểm tra ở thư mục tạm trước khi xóa ổ đích. Công cụ kiểm tra lại dung lượng và SHA-256 của từng phần khi chép lên USB. Ổ chứa `%TEMP%` cần có đủ chỗ cho ảnh đã chia. [Hướng dẫn tạo USB cài Windows của Microsoft](https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/install-windows-from-a-usb-flash-drive)

## Giới hạn

- File nguồn cần là `.iso` trên ổ cục bộ mà Windows xác định được. Công cụ chưa hỗ trợ chọn trực tiếp file `.img`, ISO trên ổ mạng hoặc tạo USB multiboot.
- Raw/DD giữ nguyên cấu trúc khởi động trong ảnh. ISO chỉ thiết kế cho CD/DVD có thể không boot từ USB ngay cả khi checksum khớp. Chọn chế độ **USB cài Windows** cho ISO Windows Setup.
- Hai chế độ Windows và WinPE tạo một phân vùng FAT32 tối đa **30 GiB**. Bộ cài vượt dung lượng này cần phương thức tạo USB khác.
- Công cụ tự chia riêng `sources\install.wim`. Nếu một file khác như `boot.wim` hoặc `install.esd` vượt giới hạn FAT32, công cụ dừng trước khi format. Công cụ cũng dừng nếu DISM không chia được ảnh thành các phần vừa FAT32.
- WinPE cần có bố cục ISO tương thích với công cụ. Hỗ trợ UEFI phụ thuộc vào trình khởi động trong ISO và kiến trúc của máy đích. Mã khởi động BIOS Legacy được cài khi ISO có `bootmgr`, `boot\BCD` và `boot\bootsect.exe` có chữ ký Microsoft hợp lệ. Khả năng boot còn phụ thuộc vào firmware và cấu hình Secure Boot của máy đích.
- Kiểm tra SHA-256 xác minh dữ liệu đã ghi hoặc chép. Kiểm tra khởi động thực tế cần thực hiện trên máy đích.

## Cách sử dụng

**Yêu cầu:** Windows có Windows PowerShell 5.1 và quyền Administrator. Chế độ Windows/WinPE sử dụng công cụ lưu trữ của Windows và DISM khi cần chia WIM.

1. Sao lưu dữ liệu trên USB hoặc ổ đích. Lưu ISO và bộ script trên một ổ khác.
2. Để `ISO-Boot-USB.cmd` và `ISO-Boot-USB.ps1` cùng thư mục. Nhấp đúp vào `ISO-Boot-USB.cmd` và chấp nhận hộp thoại UAC.
3. Chọn chế độ `1` (Raw/DD), `2` (cài Windows) hoặc `3` (WinPE).
4. Nhập đường dẫn file ISO hoặc nhấn Enter để mở hộp thoại chọn file.
5. Nhập SHA-256 từ nhà phát hành nếu có. Nếu checksum sai định dạng hoặc không khớp, công cụ sẽ dừng. Nhấn Enter để bỏ qua bước đối chiếu với nhà phát hành. Công cụ vẫn tính SHA-256 nguồn để xác minh dữ liệu sau khi ghi.
6. Xem danh sách ổ đĩa rồi nhập số **Disk** cần ghi. Kiểm tra lại hãng, model, serial, dung lượng và các phân vùng của ổ được chọn.
7. Khi công cụ cảnh báo ổ đích sẽ bị xóa, nhập `yes` để xác nhận hoặc `no` để hủy. Khi chọn ổ cứng trong máy, công cụ hiện cảnh báo màu đỏ và hỏi `yes/no` lần nữa. HDD/SSD kết nối qua USB và thiết bị chưa xác định rõ loại cũng cần xác nhận hai lần.
8. Theo dõi phần trăm ghi trên màn hình. Đợi công cụ xác minh dữ liệu và báo có thể tháo USB an toàn. Đường dẫn đầy đủ của nhật ký được in khi bắt đầu và khi kết thúc. Các file nhật ký nằm trong `%TEMP%\ISO-Boot-USB-*.txt`.
9. Cắm USB vào máy đích, mở Boot Menu và chọn mục USB phù hợp. Nếu công cụ chỉ chuẩn bị khởi động UEFI, hãy chọn mục USB dạng `UEFI`.

## Đã kiểm thử

| Hạng mục | Kết quả |
| --- | --- |
| Raw/DD trên file thử | Ghi, chèn byte đệm theo sector 512 và 4.096 byte, đọc lại và so sánh SHA-256 thành công. Đã thử với ổ đích mô phỏng đúng dung lượng 30,95 GB của USB Innostor. |
| Chọn ổ và xác nhận | Mô phỏng thành công việc chặn ổ Windows và ổ chứa ISO, hủy trước khi ghi, xác nhận một lần với USB và hai lần với HDD/SSD. |
| Windows Setup và WinPE | Kiểm tra nhận diện bố cục file mẫu, nhận diện trình khởi động UEFI, xử lý ngưỡng 4 GiB và từ chối file quá lớn không hỗ trợ chia. |
| Mount và lưu trữ Windows | Mount ISO Proxmox chỉ đọc thành công. Tạo phân vùng MBR/FAT32 trên VHD thử, chép file mẫu và xác minh SHA-256 thành công. |
| DISM | Tạo WIM nhỏ, chia thành nhiều phần SWM, áp dụng lại ảnh và đối chiếu SHA-256 các file mẫu thành công. Giới hạn 3.800 MB được kiểm tra ở tham số gọi DISM. |
| USB vật lý | Quy trình Raw/DD trước đây đã ghi Proxmox VE 9.3-1 lên USB Innostor, xác minh SHA-256 và eject thành công. Bản hiện tại chưa được thử boot Windows Setup hoặc WinPE trên USB vật lý. |

## Giấy phép MIT

Công cụ được phát hành theo giấy phép MIT. Xem toàn văn trong file [LICENSE](LICENSE) và giữ file này khi phân phối mã nguồn.
