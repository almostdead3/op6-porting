#!/bin/bash

# Exit immediately if a command exits with a non-zero status.
set -e

log_step() {
    echo ""
    echo "==================================================================="
    echo "STEP $1: $2"
    echo "==================================================================="
    echo ""
}

# --- Workflow Inputs (passed as environment variables from the YAML) ---
FIRMWARE_URL="$1"
if [ -z "$FIRMWARE_URL" ]; then
  echo "Error: Firmware URL is required. Usage: $0 <firmware_url>"
  exit 1
fi

echo "Starting Android ROM Porting script..."

# --- Setup Paths ---
ROM_ROOT="$(pwd)" # Current working directory will be the repository root
PAYLOAD_DUMPER_DIR="payload_dumper"
MY_INIT_FILES_DIR="${ROM_ROOT}/my_init_files"
FOR_OPWALLPAPER_RESOURCES_DIR="${ROM_ROOT}/for_OPWallpaperResources"
PLUGIN_FILES_DIR="${ROM_ROOT}/plugin_files"
MY_G2_FOR_SYSTEMUI_DIR="${ROM_ROOT}/my_G2/for_SystemUI"
MY_G2_FOR_SETTINGS_DIR="${ROM_ROOT}/my_G2/for_Settings"

# --- List of Unwanted Apps ---
# Add the folder names of the applications you wish to remove.
# These are typically found under /system/app, /system/priv-app, /system_ext/app, etc.
# IMPORTANT: Be extremely careful! Removing essential system apps can break your ROM.
UNWANTED_APPS=(
    "OnePlusCamera"
    "Drive"
    "Duo"
    "Gmail2"
    "Maps"
    "Music2"
    "Photos"
    "GooglePay"
    "GoogleTTS"
    "Videos"
    "YouTube"
    "HotwordEnrollmentOKGoogleWCD9340"
    "HotwordEnrollmentXGoogleWCD9340"
    "Velvet"
    "By_3rd_PlayAutoInstallConfigOverSeas"
    "OPBackup"
    "OPForum"
)

# --- Helper function for mounting and unmounting ---
# This function now accepts an optional 'read_only' parameter ("ro" for read-only, empty for read-write)
# IMPORTANT: All informational echoes are now redirected to stderr (>&2)
# so that only the loop device path is returned to stdout for variable assignment.
mount_image() {
  local img_path="$1"
  local mount_point="$2"
  local read_only_flag="$3" # "ro" for read-only, "" for read-write

  sudo mkdir -p "$mount_point" >&2
  LOOP_DEV=$(sudo losetup -f --show "$img_path")
  if [ -z "$LOOP_DEV" ]; then echo "Error: Failed to assign loop device for $img_path." >&2; return 1; fi
  echo "Loop device assigned: $LOOP_DEV" >&2

  MOUNT_CMD="sudo mount -t ext4" # Explicitly specifying ext4 for reliability
  if [ -n "$read_only_flag" ]; then
    MOUNT_CMD+=" -o $read_only_flag"
  fi
  MOUNT_CMD+=" \"$LOOP_DEV\" \"$mount_point\""

  eval "$MOUNT_CMD"

  if [ $? -ne 0 ]; then
    echo "Error: Failed to mount $img_path. Unmounting loop device." >&2
    sudo losetup -d "$LOOP_DEV" >&2 # Ensure detach even on mount failure
    return 1
  fi
  echo "$img_path" mounted to "$mount_point". >&2
  if [ -n "$read_only_flag" ]; then
    echo "  (Mounted Read-Only as requested)" >&2
  fi
  echo "$LOOP_DEV" # Only this line should go to stdout to be captured by the calling script
}

unmount_image() {
  local mount_point="$1"
  local loop_dev="$2"
  sudo sync
  echo "Syncing "$mount_point"..." >&2 # Redirect to stderr
  sudo umount "$mount_point"
  if [ $? -ne 0 ]; then echo "Error: Failed to unmount "$mount_point"." >&2; return 1; fi # Redirect to stderr
  echo "Unmounted "$mount_point"." >&2 # Redirect to stderr
  sudo losetup -d "$loop_dev"
  if [ $? -ne 0 ]; then echo "Error: Failed to detach loop device "$loop_dev"." >&2; return 1; fi # Redirect to stderr
  echo "Detached loop device "$loop_dev"." >&2 # Redirect to stderr
  sudo rmdir "$mount_point" 2>/dev/null || true # Remove if empty, suppress error if not
  echo "Cleaned up "$mount_point" directory." >&2 # Redirect to stderr
}

# --- Step: Install Dependencies ---
log_step 1 "Installing Dependencies"
sudo apt update
sudo apt install -y unace unrar zip unzip p7zip-full liblz4-tool brotli default-jre
sudo apt install -y libarchive-tools
sudo apt install -y android-sdk-libsparse-utils
sudo apt install -y e2fsprogs
sudo apt install -y zipalign

pip install protobuf

wget https://raw.githubusercontent.com/iBotPeaches/Apktool/master/scripts/linux/apktool -O apktool
wget -q https://github.com/iBotPeaches/Apktool/releases/download/v2.9.3/apktool_2.9.3.jar -O apktool.jar
chmod +x apktool apktool.jar
sudo mv apktool /usr/local/bin/
sudo mv apktool.jar /usr/local/bin/
echo "Apktool installed successfully."
echo ""

# --- Step: Download OnePlus Firmware ---
log_step 2 "Downloading OnePlus Firmware"
FIRMWARE_FILENAME=$(basename "$FIRMWARE_URL")
echo "Downloading firmware from: "$FIRMWARE_URL""
wget -q "$FIRMWARE_URL" -O "$FIRMWARE_FILENAME"
if [ ! -f "$FIRMWARE_FILENAME" ]; then
  echo "Error: Firmware download failed."
  exit 1
fi
echo "Downloaded firmware: "$FIRMWARE_FILENAME""
echo ""

# --- Step: Extract Firmware ---
log_step 3 "Extracting Firmware Archive"
mkdir -p firmware_extracted
echo "Extracting "$FIRMWARE_FILENAME"..."
if [[ "$FIRMWARE_FILENAME" == *.zip ]]; then
  unzip -q "$FIRMWARE_FILENAME" -d firmware_extracted/
elif [[ "$FIRMWARE_FILENAME" == *.rar ]]; then
  unrar x "$FIRMWARE_FILENAME" firmware_extracted/
elif [[ "$FIRMWARE_FILENAME" == *.7z ]]; then
  7z x "$FIRMWARE_FILENAME" -o firmware_extracted/
else
  echo "Error: Unsupported firmware archive format."
  exit 1
fi

if [ ! -d "firmware_extracted" ] || [ -z "$(ls -A firmware_extracted)" ]; then
    echo "Error: Firmware extraction failed or directory is empty."
    exit 1
fi
echo "Firmware extracted to firmware_extracted/"
echo ""

# --- Step: Extract Images from payload.bin (if present) ---
log_step 4 "Extracting Images from payload.bin (if present)"
if [ -f firmware_extracted/payload.bin ]; then
  echo "payload.bin found. Extracting images using payload_dumper.py from vm03/payload_dumper.git..."

  echo "Cloning https://github.com/vm03/payload_dumper.git into "$PAYLOAD_DUMPER_DIR"..."
  git clone https://github.com/vm03/payload_dumper.git "$PAYLOAD_DUMPER_DIR"
  if [ ! -d "$PAYLOAD_DUMPER_DIR" ]; then
    echo "Error: Failed to clone vm03/payload_dumper repository."
    exit 1
  fi

  if [ -f "$PAYLOAD_DUMPER_DIR/requirements.txt" ]; then
    echo "Installing payload_dumper requirements from "$PAYLOAD_DUMPER_DIR"/requirements.txt..."
    python3 -m pip install -r "$PAYLOAD_DUMPER_DIR/requirements.txt"
    if [ $? -ne 0 ]; then
      echo "Error: Failed to install payload_dumper requirements."
      rm -rf "$PAYLOAD_DUMPER_DIR"
      exit 1
    fi
  else
    echo "Warning: No requirements.txt found in "$PAYLOAD_DUMPER_DIR". Skipping pip install for this repo."
  fi

  echo "Running payload_dumper.py from "$PAYLOAD_DUMPER_DIR"/payload_dumper.py..."
  python3 "$PAYLOAD_DUMPER_DIR/payload_dumper.py" firmware_extracted/payload.bin
  
  if [ $? -ne 0 ]; then
      echo "Error: payload_dumper.py failed to extract images."
      rm -rf "$PAYLOAD_DUMPER_DIR"
      exit 1
  fi
  
  echo "Images extracted from payload.bin to output/"
  
  # --- Consolidate and Select Required Images ---
  log_step 5 "Consolidating and Selecting Required Images"
  REQUIRED_IMAGES=("system.img" "product.img" "system_ext.img" "odm.img" "vendor.img" "boot.img")
  OPTIONAL_IMAGES=("opproduct.img")
  ALL_IMAGES_FOUND=true
  TARGET_IMG_DIR="firmware_images" # Use a consistent directory for all image files
  mkdir -p "$TARGET_IMG_DIR"

  for img in "${REQUIRED_IMAGES[@]}"; do
    if [ -f "output/$img" ]; then
      echo "Found "$img""
      mv "output/$img" "$TARGET_IMG_DIR/"
    else
      echo "Warning: Required image "$img" not found in output/."
      ALL_IMAGES_FOUND=false
    fi
  done

  for img in "${OPTIONAL_IMAGES[@]}"; do
    if [ -f "output/$img" ]; then
      echo "Found optional image "$img""
      mv "output/$img" "$TARGET_IMG_DIR/"
    else
      echo "Optional image "$img" not found in output/."
    fi
  done
  
  if ! $ALL_IMAGES_FOUND; then
    echo "Error: One or more required images were not found after payload.bin extraction. Exiting."
    exit 1
  fi
  echo "Required and optional images moved to "$TARGET_IMG_DIR"/."
  rm -rf output # Clean up the dumper's output directory
  rm -rf "$PAYLOAD_DUMPER_DIR"
  
else
  echo "payload.bin not found. Proceeding with direct image files if they exist in firmware_extracted/."
  # If payload.bin is not present, assume system.img, etc., are directly in firmware_extracted.
  # Move them to firmware_images for consistency.
  log_step 5 "Consolidating direct image files (no payload.bin)"
  TARGET_IMG_DIR="firmware_images"
  mkdir -p "$TARGET_IMG_DIR"
  for img_file in "firmware_extracted/"*.img; do
    if [ -f "$img_file" ]; then
      echo "Found direct image file: "$(basename "$img_file")""
      mv "$img_file" "$TARGET_IMG_DIR/"
    fi
  done
  echo "Image files moved to "$TARGET_IMG_DIR"/."
fi
echo ""

log_step 6 "Cleaning up initial downloaded files"
sudo rm -f "$FIRMWARE_FILENAME" # This is the downloaded zip/archive
sudo rm -rf firmware_extracted # Remove the extraction dir completely
echo "Deleted downloaded firmware archive and firmware_extracted directory."
echo ""

# --- NEW Proposed Step Flow: Create, Copy, Merge, then Modify ---

# --- Create empty system_new.img ---
log_step 7 "Creating empty system_new.img (5.22 GB)" # Renamed from 10
TARGET_SYSTEM_IMG_SIZE_BYTES=5072 # 5.22 GB as requested
SYSTEM_NEW_IMG_NAME="system_new.img"

echo "Creating an empty EXT4 image file: "$SYSTEM_NEW_IMG_NAME" with size ${TARGET_SYSTEM_IMG_SIZE_BYTES} bytes."
# Create an empty file first, then format it.
dd if=/dev/zero of="$SYSTEM_NEW_IMG_NAME" bs=1M count="$TARGET_SYSTEM_IMG_SIZE_BYTES"
if [ $? -ne 0 ]; then echo "Error: Failed to create empty file for system_new.img."; exit 1; fi

sudo mkfs.ext4 -L system "$SYSTEM_NEW_IMG_NAME"
if [ $? -ne 0 ]; then echo "Error: Failed to format "$SYSTEM_NEW_IMG_NAME" as ext4."; exit 1; fi

sudo tune2fs -c0 -i0 "$SYSTEM_NEW_IMG_NAME"
if [ $? -ne 0 ]; then echo "Error: Failed to disable automatic filesystem checks for system_new.img."; exit 1; fi

echo ""$SYSTEM_NEW_IMG_NAME" created."
echo ""

# --- Mount system_new.img and original images, then copy contents to system_new.img ---
log_step 8 "Mounting images and copying contents to system_new.img" # Renamed from 11/12/13

SYSTEM_NEW_IMG_PATH="$SYSTEM_NEW_IMG_NAME"
SYSTEM_NEW_MOUNT_POINT="system_new_final_mount_point" # This will become the main mount point for modifications later

# Mount system_new.img (read-write as destination)
SYSTEM_NEW_LOOP_DEV=$(mount_image "$SYSTEM_NEW_IMG_PATH" "$SYSTEM_NEW_MOUNT_POINT" "") # "" for read-write
if [ $? -ne 0 ]; then echo "Failed to mount "$SYSTEM_NEW_IMG_PATH". Exiting."; exit 1; fi
echo ""$SYSTEM_NEW_IMG_PATH" mounted to "$SYSTEM_NEW_MOUNT_POINT"."

# Copy from original system.img
ORIGINAL_SYSTEM_IMG_PATH="firmware_images/system.img"
ORIGINAL_SYSTEM_MOUNT_POINT="original_system_mount_point"
if [ -f "$ORIGINAL_SYSTEM_IMG_PATH" ]; then
    echo "Mounting "$ORIGINAL_SYSTEM_IMG_PATH" for copying (Read-Only as requested)..."
    ORIGINAL_SYSTEM_LOOP_DEV=$(mount_image "$ORIGINAL_SYSTEM_IMG_PATH" "$ORIGINAL_SYSTEM_MOUNT_POINT" "ro") # "ro" for read-only
    if [ $? -ne 0 ]; then echo "Failed to mount "$ORIGINAL_SYSTEM_IMG_PATH". Skipping copy from it."; else
        echo "Copying contents from "$ORIGINAL_SYSTEM_MOUNT_POINT" to "$SYSTEM_NEW_MOUNT_POINT"/..."
        sudo cp -a "$ORIGINAL_SYSTEM_MOUNT_POINT/." "$SYSTEM_NEW_MOUNT_POINT/"
        if [ $? -ne 0 ]; then echo "Error: Failed to copy contents from "$ORIGINAL_SYSTEM_IMG_PATH"."; exit 1; fi
        echo "Contents copied successfully from "$ORIGINAL_SYSTEM_IMG_PATH"."
        unmount_image "$ORIGINAL_SYSTEM_MOUNT_POINT" "$ORIGINAL_SYSTEM_LOOP_DEV"
        echo ""$ORIGINAL_SYSTEM_IMG_PATH" unmounted."
    fi
else
    echo "Warning: "$ORIGINAL_SYSTEM_IMG_PATH" not found. Skipping copy from it."
fi

# Copy from original system_ext.img
ORIGINAL_SYSTEM_EXT_IMG_PATH="firmware_images/system_ext.img"
ORIGINAL_SYSTEM_EXT_MOUNT_POINT="original_system_ext_mount_point"
if [ -f "$ORIGINAL_SYSTEM_EXT_IMG_PATH" ]; then
    echo "Mounting "$ORIGINAL_SYSTEM_EXT_IMG_PATH" for copying (Read-Only as requested)..."
    ORIGINAL_SYSTEM_EXT_LOOP_DEV=$(mount_image "$ORIGINAL_SYSTEM_EXT_IMG_PATH" "$ORIGINAL_SYSTEM_EXT_MOUNT_POINT" "ro") # "ro" for read-only
    if [ $? -ne 0 ]; then echo "Failed to mount "$ORIGINAL_SYSTEM_EXT_IMG_PATH". Skipping copy from it."; else
        echo "Copying contents from "$ORIGINAL_SYSTEM_EXT_MOUNT_POINT" to "$SYSTEM_NEW_MOUNT_POINT"/system_ext/..."
        sudo mkdir -p "${SYSTEM_NEW_MOUNT_POINT}/system_ext" # Ensure destination exists
        sudo cp -a "$ORIGINAL_SYSTEM_EXT_MOUNT_POINT/." "${SYSTEM_NEW_MOUNT_POINT}/system_ext/"
        if [ $? -ne 0 ]; then echo "Error: Failed to copy contents from "$ORIGINAL_SYSTEM_EXT_IMG_PATH"."; exit 1; fi
        echo "Contents copied successfully from "$ORIGINAL_SYSTEM_EXT_IMG_PATH"."
        unmount_image "$ORIGINAL_SYSTEM_EXT_MOUNT_POINT" "$ORIGINAL_SYSTEM_EXT_LOOP_DEV"
        echo ""$ORIGINAL_SYSTEM_EXT_IMG_PATH" unmounted."
    fi
else
    echo "Warning: "$ORIGINAL_SYSTEM_EXT_IMG_PATH" not found. Skipping copy from it."
fi

# Copy from original product.img
ORIGINAL_PRODUCT_IMG_PATH="firmware_images/product.img"
ORIGINAL_PRODUCT_MOUNT_POINT="original_product_mount_point"
if [ -f "$ORIGINAL_PRODUCT_IMG_PATH" ]; then
    echo "Mounting "$ORIGINAL_PRODUCT_IMG_PATH" for copying (Read-Only as requested)..."
    ORIGINAL_PRODUCT_LOOP_DEV=$(mount_image "$ORIGINAL_PRODUCT_IMG_PATH" "$ORIGINAL_PRODUCT_MOUNT_POINT" "ro") # "ro" for read-only
    if [ $? -ne 0 ]; then echo "Failed to mount "$ORIGINAL_PRODUCT_IMG_PATH". Skipping copy from it."; else
        echo "Copying contents from "$ORIGINAL_PRODUCT_MOUNT_POINT" to "$SYSTEM_NEW_MOUNT_POINT"/product/..."
        sudo mkdir -p "${SYSTEM_NEW_MOUNT_POINT}/product" # Ensure destination exists
        sudo cp -a "$ORIGINAL_PRODUCT_MOUNT_POINT/." "${SYSTEM_NEW_MOUNT_POINT}/product/"
        if [ $? -ne 0 ]; then echo "Error: Failed to copy contents from "$ORIGINAL_PRODUCT_IMG_PATH"."; exit 1; fi
        echo "Contents copied successfully from "$ORIGINAL_PRODUCT_IMG_PATH"."
        unmount_image "$ORIGINAL_PRODUCT_MOUNT_POINT" "$ORIGINAL_PRODUCT_LOOP_DEV"
        echo ""$ORIGINAL_PRODUCT_IMG_PATH" unmounted."
    fi
else
    echo "Warning: "$ORIGINAL_PRODUCT_IMG_PATH" not found. Skipping copy from it."
fi

echo "All specified images copied to "$SYSTEM_NEW_MOUNT_POINT"."

# --- Unmount the final system_new.img now that copying is done ---
log_step 9 "Syncing and Unmounting the newly created system_new.img" # Renamed from 16
unmount_image "$SYSTEM_NEW_MOUNT_POINT" "$SYSTEM_NEW_LOOP_DEV"
echo ""$SYSTEM_NEW_IMG_NAME" unmounted."
echo ""

# --- Clean up original images and rename the new one ---
log_step 10 "Cleaning up original images and renaming system_new.img to system.img" # New step

echo "Deleting original system.img, system_ext.img, product.img from firmware_images/..."
sudo rm -f firmware_images/system.img
sudo rm -f firmware_images/system_ext.img
sudo rm -f firmware_images/product.img
echo "Original images deleted."

echo "Renaming "$SYSTEM_NEW_IMG_NAME" to system.img..."
sudo mv "$SYSTEM_NEW_IMG_NAME" "firmware_images/system.img" # Move to firmware_images dir for consistency
SYSTEM_IMG_PATH="firmware_images/system.img" # Update path to point to the new, renamed image
echo "system_new.img renamed to system.img."
echo ""

# --- Mount the new system.img (which was system_new.img) for modifications ---
log_step 11 "Mounting the new system.img for modifications" # New step
SYSTEM_MOUNT_POINT="system_mount_point" # Re-use this mount point for the main image
SYSTEM_LOOP_DEV=$(mount_image "$SYSTEM_IMG_PATH" "$SYSTEM_MOUNT_POINT" "") # "" for read-write
if [ $? -ne 0 ]; then echo "Failed to mount the new system.img for modifications. Exiting."; exit 1; fi
echo "New system.img mounted to "$SYSTEM_MOUNT_POINT" for modifications."
echo ""

# --- Step 11.1: Save the ORIGINAL SELinux labels before anything is modified ---
log_step 11.1 "Saving original SELinux labels of all files (before modifications)"
ORIGINAL_LABELS_FILE="${ROM_ROOT}/original_selinux_labels.json"
sudo python3 - "$SYSTEM_MOUNT_POINT" "$ORIGINAL_LABELS_FILE" <<'PYEOF'
import os, sys, json
root, out = sys.argv[1], sys.argv[2]
labels = {}
for d, ds, fs in os.walk(root):
    for n in ds + fs:
        p = os.path.join(d, n)
        try:
            v = os.getxattr(p, "security.selinux", follow_symlinks=False)
        except OSError:
            continue
        labels[os.path.relpath(p, root)] = v.decode(errors="replace")
json.dump(labels, open(out, "w"))
print("Saved %d original labels to %s" % (len(labels), out))
PYEOF
echo ""

# --- NEW: Apktool Framework Setup ---
log_step 12 "Apktool Framework Setup" # New step, renumbering subsequent
echo "Emptying Apktool framework directory to ensure a clean slate..."
sudo apktool empty-framework-dir
if [ $? -eq 0 ]; then
  echo "Apktool framework directory cleared successfully."
else
  echo "Warning: apktool empty-framework-dir command completed with a non-zero exit code. This might indicate nothing was there to clean, or a minor issue. Proceeding."
fi

echo "Installing Apktool frameworks..."
FRAMEWORK_APK="${SYSTEM_MOUNT_POINT}/system/framework/framework-res.apk" # Correct path
if [ -f "$FRAMEWORK_APK" ]; then
  sudo apktool if "$FRAMEWORK_APK"
  if [ $? -ne 0 ]; then echo "Apktool framework installation failed! Check framework-res.apk path and file integrity."; exit 1; fi
  echo "Apktool framework installed successfully."
else
  echo "Error: framework-res.apk not found at "$FRAMEWORK_APK". Cannot install framework. Ensure your ROM files are correctly extracted."
  exit 1
fi
echo ""

# --- Step: Delete unwanted apps ---
log_step 13 "Deleting unwanted apps" # Renumbered from 12

if [ ${#UNWANTED_APPS[@]} -eq 0 ]; then
    echo "No apps specified in UNWANTED_APPS list. Skipping app removal."
else
    echo "Starting removal of unwanted applications..."

    APP_BASE_PATHS=(
        "${SYSTEM_MOUNT_POINT}/system/app"
        "${SYSTEM_MOUNT_POINT}/system/priv-app"
        "${SYSTEM_MOUNT_POINT}/product/app"
        "${SYSTEM_MOUNT_POINT}/product/priv-app"
        "${SYSTEM_MOUNT_POINT}/system_ext/app"
        "${SYSTEM_MOUNT_POINT}/system_ext/priv-app"
        "${SYSTEM_MOUNT_POINT}/vendor/app" # Keeping as common location
        "${SYSTEM_MOUNT_POINT}/vendor/priv-app" # Keeping as common location
        "${SYSTEM_MOUNT_POINT}/odm/app" # Keeping as common location
        "${SYSTEM_MOUNT_POINT}/odm/priv-app" # Keeping as common location
        "${SYSTEM_MOUNT_POINT}/system/reserve" # Added as requested by user
    )

    APPS_REMOVED=0
    for app_name in "${UNWANTED_APPS[@]}"; do
        FOUND_AND_REMOVED=false
        echo "  - Looking for app: "$app_name""
        for base_path in "${APP_BASE_PATHS[@]}"; do
            APP_PATH="${base_path}/${app_name}"
            if [ -d "$APP_PATH" ]; then
                echo "    -> Found at "$APP_PATH". Deleting..."
                sudo rm -rf "$APP_PATH"
                if [ $? -eq 0 ]; then
                    echo "    -> Successfully removed "$app_name"."
                    FOUND_AND_REMOVED=true
                    APPS_REMOVED=$((APPS_REMOVED + 1))
                else
                    echo "    -> Failed to remove "$app_name" from "$base_path"."
                fi
                # We assume an app folder name is unique, so once found and removed, move to next app
                break
            fi
        done
        if [ "$FOUND_REMOVED" = false ]; then
            echo "    -> Warning: App folder '"$app_name"' not found in any standard app location."
        fi
    done

    if [ "$APPS_REMOVED" -eq 0 ]; then
        echo "No unwanted apps were found or removed based on the defined list."
    else
        echo "Total "$APPS_REMOVED" unwanted app(s) removed."
    fi
fi
echo "Unwanted apps removal complete."

# --- Perform all modifications on the newly mounted system.img ---
# (This includes content that was previously in system_ext and product)

# Modify build.prop (within mounted system.img)
log_step 12.1 "Modifying build.prop within mounted system.img"
SYSTEM_BUILD_PROP="${SYSTEM_MOUNT_POINT}/system/build.prop"
SOURCE_BUILD_PROP=""

if [ ! -f "$SYSTEM_BUILD_PROP" ]; then
  echo "Error: "$SYSTEM_BUILD_PROP" not found. Cannot modify build.prop."
  unmount_image "$SYSTEM_MOUNT_POINT" "$SYSTEM_LOOP_DEV" # Clean up before exiting
  exit 1
fi

# Try mounting odm.img first
ORIGINAL_ODM_IMG_PATH="firmware_images/odm.img"
ORIGINAL_ODM_MOUNT_POINT="original_odm_mount_point"
ODT_BUILD_PROP_SOURCE=""

if [ -f "$ORIGINAL_ODM_IMG_PATH" ]; then
    echo "Mounting "$ORIGINAL_ODM_IMG_PATH" to "$ORIGINAL_ODM_MOUNT_POINT" (Read-Only)..."
    ORIGINAL_ODM_LOOP_DEV=$(mount_image "$ORIGINAL_ODM_IMG_PATH" "$ORIGINAL_ODM_MOUNT_POINT" "ro")
    if [ $? -eq 0 ]; then
        ODT_BUILD_PROP_SOURCE="${ORIGINAL_ODM_MOUNT_POINT}/etc/buildinfo/build.prop"
        if [ -f "$ODT_BUILD_PROP_SOURCE" ]; then
            SOURCE_BUILD_PROP="$ODT_BUILD_PROP_SOURCE"
            echo "Found source build.prop in odm.img at "$ODT_BUILD_PROP_SOURCE"."
            # Extract lines immediately while mounted
            echo "Extracting lines from "$SOURCE_BUILD_PROP"..."
            awk '/# autogenerated by oem_log_prop.sh/{flag=1} flag' "$SOURCE_BUILD_PROP" > tmp_lines.txt
            if [ ! -s tmp_lines.txt ]; then
              echo "Warning: No lines found to copy from "$SOURCE_BUILD_PROP" starting from '# autogenerated by oem_log_prop.sh'. Clearing SOURCE_BUILD_PROP."
              SOURCE_BUILD_PROP="" # Clear if no relevant lines found, so opproduct.img is checked
            fi
        else
            echo "Warning: build.prop not found in mounted odm.img at "$ODT_BUILD_PROP_SOURCE"."
        fi
        unmount_image "$ORIGINAL_ODM_MOUNT_POINT" "$ORIGINAL_ODM_LOOP_DEV"
        echo ""$ORIGINAL_ODM_IMG_PATH" unmounted."
    else
        echo "Failed to mount "$ORIGINAL_ODM_IMG_PATH". Skipping build.prop check in odm.img."
    fi
fi

# If not found in odm.img, try opproduct.img
if [ -z "$SOURCE_BUILD_PROP" ]; then
    ORIGINAL_OPPRODUCT_IMG_PATH="firmware_images/opproduct.img"
    ORIGINAL_OPPRODUCT_MOUNT_POINT="original_opproduct_mount_point"
    if [ -f "$ORIGINAL_OPPRODUCT_IMG_PATH" ]; then
        echo "Warning: No build.prop found in odm.img. Mounting "$ORIGINAL_OPPRODUCT_IMG_PATH" to "$ORIGINAL_OPPRODUCT_MOUNT_POINT" (Read-Only)..."
        ORIGINAL_OPPRODUCT_LOOP_DEV=$(mount_image "$ORIGINAL_OPPRODUCT_IMG_PATH" "$ORIGINAL_OPPRODUCT_MOUNT_POINT" "ro")
        if [ $? -eq 0 ]; then
            SOURCE_BUILD_PROP="${ORIGINAL_OPPRODUCT_MOUNT_POINT}/build.prop"
            if [ -f "$SOURCE_BUILD_PROP" ]; then
                echo "Found source build.prop in opproduct.img at "$SOURCE_BUILD_PROP"."
                # Extract lines immediately while mounted
                echo "Extracting lines from "$SOURCE_BUILD_PROP"..."
                awk '/# autogenerated by oem_log_prop.sh/{flag=1} flag' "$SOURCE_BUILD_PROP" > tmp_lines.txt
                if [ ! -s tmp_lines.txt ]; then
                  echo "Warning: No lines found to copy from "$SOURCE_BUILD_PROP" starting from '# autogenerated by oem_log_prop.sh'. Clearing SOURCE_BUILD_PROP."
                  SOURCE_BUILD_PROP="" # Clear if no relevant lines found
                fi
            else
                echo "Warning: build.prop not found in mounted opproduct.img at "$SOURCE_BUILD_PROP"."
                SOURCE_BUILD_PROP="" # Ensure it's clear if file not found
            fi
            unmount_image "$ORIGINAL_OPPRODUCT_MOUNT_POINT" "$ORIGINAL_OPPRODUCT_LOOP_DEV"
            echo ""$ORIGINAL_OPPRODUCT_IMG_PATH" unmounted."
        else
            echo "Failed to mount "$ORIGINAL_OPPRODUCT_IMG_PATH". Skipping build.prop check in opproduct.img."
        fi
    else
        echo "Warning: Neither odm.img nor opproduct.img found or contained build.prop. Skipping source build.prop modification."
    fi
fi

# This block now operates on tmp_lines.txt which has been created earlier if a source build.prop was found.
# The condition `if [ -n "$SOURCE_BUILD_PROP" ]` is no longer strictly needed here,
# as `tmp_lines.txt` existence/content check is more direct.
if [ -f "tmp_lines.txt" ]; then # Check if the temp file exists at all
  if [ ! -s tmp_lines.txt ]; then
    echo "Warning: tmp_lines.txt is empty. No lines to append."
  else
    echo "Appending lines to "$SYSTEM_BUILD_PROP"..."
    sudo awk '/# end build properties/ && !x {print; system("cat tmp_lines.txt"); x=1; next} 1' "$SYSTEM_BUILD_PROP" > tmp_build.prop && sudo mv tmp_build.prop "$SYSTEM_BUILD_PROP"
    sudo chown 0:0 "$SYSTEM_BUILD_PROP"
    sudo chmod 0600 "$SYSTEM_BUILD_PROP"
  fi
  rm -f tmp_lines.txt # Always clean up the temporary file
else
  echo "No suitable source build.prop found to extract lines from."
fi

# This check is technically redundant if SOURCE_BUILD_PROP is checked above, but harmless.
if [ -z "$SOURCE_BUILD_PROP" ]; then
  echo "No source build.prop found from odm.img or opproduct.img. Skipping build.prop append from source."
fi

echo "Adding 'ro.boot.cust=6' to "$SYSTEM_BUILD_PROP"..."
PROPERTY_LINE="ro.boot.cust=6"

echo "$PROPERTY_LINE" | sudo tee -a "$SYSTEM_BUILD_PROP" > /dev/null

echo "ro.boot.cust=6 successfully added."
echo "Verifying last 3 lines of "$SYSTEM_BUILD_PROP" to confirm format:"
sudo tail -n 3 "$SYSTEM_BUILD_PROP"

echo "build.prop modification complete."

# Create empty keylayout files (within mounted system.img)
log_step 12.2 "Creating empty keylayout files within mounted system.img" # Renamed from 7.2
KEYLAYOUT_DIR="${SYSTEM_MOUNT_POINT}/system/usr/keylayout"
sudo mkdir -p "$KEYLAYOUT_DIR"

echo "Creating empty uinput-fpc.kl and uinput-goodix.kl..."
sudo touch "$KEYLAYOUT_DIR/uinput-fpc.kl"
sudo touch "$KEYLAYOUT_DIR/uinput-goodix.kl"
echo "Keylayout files created."

# Replace init Binary (from repo) (within mounted system.img)
log_step 12.3 "Replacing init Binary within mounted system.img" # Renamed from 7.3
SOURCE_INIT_PATH="${MY_INIT_FILES_DIR}/init"
INIT_TARGET_PATH="${SYSTEM_MOUNT_POINT}/system/bin/init"

if [ ! -f "$SOURCE_INIT_PATH" ]; then
  echo "Warning: Custom init binary not found at "$SOURCE_INIT_PATH"."
  echo "Skipping init replacement. If you intended to replace init, please place your 'init' file in the 'my_init_files' directory in your repository root."
else
  echo "Custom init binary found at "$SOURCE_INIT_PATH"."
  if [ -f "$INIT_TARGET_PATH" ]; then
    echo "Deleting old init: "$INIT_TARGET_PATH""
    sudo rm "$INIT_TARGET_PATH"
  else
    echo "Old init not found at "$INIT_TARGET_PATH", will place new one."
  fi
  echo "Copying new init from "$SOURCE_INIT_PATH" to "$INIT_TARGET_PATH" and setting permissions."
  sudo cp "$SOURCE_INIT_PATH" "$INIT_TARGET_PATH"
  sudo chown 1000:1000 "$INIT_TARGET_PATH"
  sudo chmod 0755 "$INIT_TARGET_PATH"
  echo "Init binary replaced and permissions set."
fi

# Downloading baksmali/smali
log_step 12.3.1 "Downloading baksmali and smali"
# Download baksmali/smali if not present
if [ ! -f "$ROM_ROOT/baksmali.jar" ]; then
  wget -q https://github.com/baksmali/smali/releases/download/v2.5.2/baksmali-2.5.2.jar -O "$ROM_ROOT/baksmali.jar"
fi
if [ ! -f "$ROM_ROOT/smali.jar" ]; then
  wget -q https://github.com/baksmali/smali/releases/download/v2.5.2/smali-2.5.2.jar -O "$ROM_ROOT/smali.jar"
fi
echo "baksmali and smali downloaded successfully."

# Patch services.jar (Smali Modification) (within mounted system.img)
log_step 12.4 "Patching services.jar (Smali Modification) within mounted system.img"
SERVICES_JAR_PATH="${SYSTEM_MOUNT_POINT}/system/framework/services.jar"
CLASSES2_TEMP_DIR="${ROM_ROOT}/classes2_dex_patch_temp"

if [ ! -f "$SERVICES_JAR_PATH" ]; then
  echo "Error: services.jar not found at "$SERVICES_JAR_PATH"."
  unmount_image "$SYSTEM_MOUNT_POINT" "$SYSTEM_LOOP_DEV"
  exit 1
fi

echo "Creating temporary directory for classes2.dex processing: $CLASSES2_TEMP_DIR"
mkdir -p "$CLASSES2_TEMP_DIR"
echo "Extracting classes2.dex from services.jar to temporary folder..."
unzip -o "$SERVICES_JAR_PATH" classes2.dex -d "$CLASSES2_TEMP_DIR"
if [ ! -f "$CLASSES2_TEMP_DIR/classes2.dex" ]; then
  echo "Error: classes2.dex not found after extraction."
  exit 1
fi
echo "classes2.dex extracted to $CLASSES2_TEMP_DIR/classes2.dex"

echo "Decompiling only classes2.dex to smali into: $CLASSES2_TEMP_DIR/classes2_smali_output"
java -jar "$ROM_ROOT/baksmali.jar" d "$CLASSES2_TEMP_DIR/classes2.dex" -o "$CLASSES2_TEMP_DIR/classes2_smali_output"
if [ $? -ne 0 ]; then echo "Baksmali decompilation failed for classes2.dex."; exit 1; fi

SMALI_FILE="$CLASSES2_TEMP_DIR/classes2_smali_output/com/android/server/wm/ActivityTaskManagerService\$LocalService.smali"
if [ ! -f "$SMALI_FILE" ]; then
  echo "Error: Smali file not found at $SMALI_FILE. Decompilation might have failed or path is incorrect."
  exit 1
fi

echo "Applying smali modifications to $SMALI_FILE..."

sudo awk 'BEGIN { p=0 } /invoke-static[[:space:]]*\{\}[[:space:]]*,[[:space:]]*Landroid\/os\/Build;->isBuildConsistent\(\)Z/ { p=1; print; next } p==1 && /^[[:space:]]*$/ { print; next } p==1 && /move-result v1/ { print; getline nextline; while (nextline ~ /^[[:space:]]*$/) { print nextline; getline nextline } if (nextline ~ /if-nez v1, :cond_42/) { match(nextline, /^[[:space:]]*/); indent=substr(nextline, RSTART, RLENGTH); print indent "const/4 v1, 0x1"; sub(/:cond_42/, ":cond_43", nextline); print nextline; p=0; next } else { print nextline; p=0 } } { gsub(/:cond_42/, ":cond_43"); gsub(/goto :goto_47/, "goto :goto_48"); gsub(/:goto_47/, ":goto_48"); gsub(/:try_end_43/, ":try_end_44"); gsub(/:try_start_47/, ":try_start_48"); gsub(/:try_end_48/, ":try_end_49"); print }' "$SMALI_FILE" > "$SMALI_FILE.tmp" && mv "$SMALI_FILE.tmp" "$SMALI_FILE"

echo "Recompiling classes2.dex from patched smali..."
java -jar "$ROM_ROOT/smali.jar" a "$CLASSES2_TEMP_DIR/classes2_smali_output" -o "$CLASSES2_TEMP_DIR/classes2.dex"
if [ $? -ne 0 ]; then echo "Smali recompilation failed for classes2.dex."; exit 1; fi
echo "classes2.dex recompiled successfully."

echo "Updating services.jar with new classes2.dex..."
sudo zip -d "$SERVICES_JAR_PATH" classes2.dex
sudo zip -j "$SERVICES_JAR_PATH" "$CLASSES2_TEMP_DIR/classes2.dex"
echo "services.jar updated successfully."

sudo rm -rf "$CLASSES2_TEMP_DIR"
echo ""

# Replace OPWallpaperResources.apk (now in system_ext part of the merged system.img)
log_step 12.5 "Replacing OPWallpaperResources.apk in merged image" # Adjusted from 8
TARGET_APK_DIR="${SYSTEM_MOUNT_POINT}/system_ext/app/OPWallpaperResources"
TARGET_APK_PATH="$TARGET_APK_DIR/OPWallpaperResources.apk"
SOURCE_APK_PATH="${FOR_OPWALLPAPER_RESOURCES_DIR}/OPWallpaperResources.apk"

echo "Attempting to replace OPWallpaperResources.apk..."

if [ ! -d "$TARGET_APK_DIR" ]; then
  echo "Warning: Target directory not found in merged image: "$TARGET_APK_DIR". Skipping OPWallpaperResources.apk replacement."
else
  if [ -f "$TARGET_APK_PATH" ]; then
    echo "Deleting original OPWallpaperResources.apk: "$TARGET_APK_PATH""
    sudo rm "$TARGET_APK_PATH"
    if [ $? -ne 0 ]; then echo "Failed to delete original OPWallpaperResources.apk."; fi
  else
    echo "Original OPWallpaperResources.apk not found at "$TARGET_APK_PATH" (might be already deleted or path is wrong, proceeding)."
  fi

  if [ ! -f "$SOURCE_APK_PATH" ]; then
    echo "Error: Custom OPWallpaperResources.apk not found at source: "$SOURCE_APK_PATH". Cannot replace."
  else
    echo "Copying custom OPWallpaperResources.apk from "$SOURCE_APK_PATH" to "$TARGET_APK_DIR""
    sudo cp "$SOURCE_APK_PATH" "$TARGET_APK_DIR/"
    if [ $? -ne 0 ]; then echo "Failed to copy custom OPWallpaperResources.apk."; fi
    echo "OPWallpaperResources.apk replaced successfully."

    sudo chown 0:0 "$TARGET_APK_PATH"
    sudo chmod 0644 "$TARGET_APK_PATH"
    echo "Permissions for "$TARGET_APK_PATH" set."
  fi
fi
echo "OPWallpaperResources.apk modification complete."

# Modify OPSystemUI.apk (now in system_ext part of the merged system.img)
log_step 12.6 "Modifying OPSystemUI.apk in merged image"
APK_PATH="${SYSTEM_MOUNT_POINT}/system_ext/priv-app/OPSystemUI/OPSystemUI.apk"
DECOMPILED_DIR="${ROM_ROOT}/OPSystemUI_dex_patch_temp"

if [ ! -f "$APK_PATH" ]; then
  echo "Error: OPSystemUI.apk not found at $APK_PATH. Skipping OPSystemUI.apk modification."
else
  echo "Extracting classes2.dex and classes.dex from $APK_PATH..."
  mkdir -p "$DECOMPILED_DIR"
  unzip -o "$APK_PATH" classes2.dex -d "$DECOMPILED_DIR"
  unzip -o "$APK_PATH" classes.dex -d "$DECOMPILED_DIR"

  # Decompile classes2.dex
  if [ -f "$DECOMPILED_DIR/classes2.dex" ]; then
    java -jar "$ROM_ROOT/baksmali.jar" d "$DECOMPILED_DIR/classes2.dex" -o "$DECOMPILED_DIR/classes2_smali_output"
    if [ $? -ne 0 ]; then echo "Baksmali decompilation failed for OPSystemUI.apk classes2.dex."; exit 1; fi

  OP_VOLUME_DIALOG_IMPL_FILE="$DECOMPILED_DIR/classes2_smali_output/com/oneplus/volume/OpVolumeDialogImpl.smali"
  if [ -f "$OP_VOLUME_DIALOG_IMPL_FILE" ]; then
    echo "Modifying OpVolumeDialogImpl.smali..."
    sudo awk 'f && $0=="    const/4 p0, 0x0"{$0="    const/4 p0, 0x1"; f=0} /^\.method private isLandscape\(\)Z$/{f=1} f && /^\.end method$/{f=0} {print}' "$OP_VOLUME_DIALOG_IMPL_FILE" > tmp && mv tmp "$OP_VOLUME_DIALOG_IMPL_FILE"
    sudo awk 'f && /const\/16 v4, 0x13/{$0=gensub(/const\/16 v4, 0x13/, "const/16 v4, 0x15", "g")} /^\.method private setDialogWidthH\(I\)V$/{f=1} f && /^\.end method/{f=0} {print}' "$OP_VOLUME_DIALOG_IMPL_FILE" > tmp && mv tmp "$OP_VOLUME_DIALOG_IMPL_FILE"
  else
    echo "Warning: OpVolumeDialogImpl.smali not found. Skipping modification."
  fi

  OP_OUTPUT_CHOOSER_DIALOG_FILE="$DECOMPILED_DIR/classes2_smali_output/com/oneplus/volume/OpOutputChooserDialog.smali"
  if [ -f "$OP_OUTPUT_CHOOSER_DIALOG_FILE" ]; then
    echo "Modifying OpOutputChooserDialog.smali..."
    sudo awk 'f && $0=="    const/4 p0, 0x0"{$0="    const/4 p0, 0x1"; f=0} /^\.method private isLandscape\(\)Z$/{f=1} f && /^\.end method$/{f=0} {print}' "$OP_OUTPUT_CHOOSER_DIALOG_FILE" > tmp && mv tmp "$OP_OUTPUT_CHOOSER_DIALOG_FILE"
  else
    echo "Warning: OpOutputChooserDialog.smali not found. Skipping modification."
  fi

  TARGET_SMALI_DIR="$DECOMPILED_DIR/classes2_smali_output/com/oneplus/custom/utils"
  ORIGINAL_SMALI_FILE="$TARGET_SMALI_DIR/OpCustomizeSettingsG2.smali"
  NEW_SMALI_FILE="${MY_G2_FOR_SYSTEMUI_DIR}/OpCustomizeSettingsG2.smali" 

  if [ ! -d "$TARGET_SMALI_DIR" ]; then
    echo "Error: Target Smali directory not found: "$TARGET_SMALI_DIR""
    echo "Please verify the 'smali_classesX' folder (e.g., smali_classes2) or the path 'com/oneplus/custom/utils' within OPSystemUI.apk's decompiled structure."
  else
    if [ -f "$ORIGINAL_SMALI_FILE" ]; then
      echo "Deleting original OpCustomizeSettingsG2.smali: "$ORIGINAL_SMALI_FILE""
      sudo rm "$ORIGINAL_SMALI_FILE"
      if [ $? -ne 0 ]; then echo "Failed to delete original OpCustomizeSettingsG2.smali."; fi
    else
      echo "Original OpCustomizeSettingsG2.smali not found at "$ORIGINAL_SMALI_FILE" (might be already deleted or path is wrong, proceeding)."
    fi

    if [ ! -f "$NEW_SMALI_FILE" ]; then
      echo "Error: New OpCustomizeSettingsG2.smali not found at source: "$NEW_SMALI_FILE""
      echo "Please ensure '"$NEW_SMALI_FILE"' is in your repository and accessible."
    else
      echo "Copying new OpCustomizeSettingsG2.smali from "$NEW_SMALI_FILE" to "$TARGET_SMALI_DIR""
      sudo cp "$NEW_SMALI_FILE" "$TARGET_SMALI_DIR/"
      if [ $? -ne 0 ]; then echo "Failed to copy new OpCustomizeSettingsG2.smali."; fi
      echo "OpCustomizeSettingsG2.smali replaced successfully."
    fi
  fi

  PLUGIN_DEST_DIR="$DECOMPILED_DIR/classes2_smali_output/com/oneplus/plugin"
  echo "Replacing plugin files in "$PLUGIN_DEST_DIR"..."

  if [ ! -d "$PLUGIN_FILES_DIR" ]; then
    echo "Error: Source plugin directory '"$PLUGIN_FILES_DIR"' not found. Cannot replace plugin files."
  else
    if [ -d "$PLUGIN_DEST_DIR" ]; then
      sudo rm -rf "$PLUGIN_DEST_DIR"/*
    else
      sudo mkdir -p "$PLUGIN_DEST_DIR"
    fi

    sudo cp -r "$PLUGIN_FILES_DIR"/* "$PLUGIN_DEST_DIR/"
    if [ $? -ne 0 ]; then echo "Error: Failed to copy new plugin files."; fi
    echo "Plugin files replaced."
  fi

    java -jar "$ROM_ROOT/smali.jar" a "$DECOMPILED_DIR/classes2_smali_output" -o "$DECOMPILED_DIR/classes2.dex"
    if [ $? -ne 0 ]; then echo "Smali recompilation failed for OPSystemUI.apk classes2.dex."; exit 1; fi
    sudo zip -d "$APK_PATH" classes2.dex
    sudo zip -j "$APK_PATH" "$DECOMPILED_DIR/classes2.dex"
  fi

  # Decompile classes.dex
  if [ -f "$DECOMPILED_DIR/classes.dex" ]; then
    java -jar "$ROM_ROOT/baksmali.jar" d "$DECOMPILED_DIR/classes.dex" -o "$DECOMPILED_DIR/classes_smali_output"
    if [ $? -ne 0 ]; then echo "Baksmali decompilation failed for OPSystemUI.apk classes.dex."; exit 1; fi

  VOLUME_DIALOG_IMPL_FILE="$DECOMPILED_DIR/classes_smali_output/com/android/systemui/volume/VolumeDialogImpl.smali"
  if [ -f "$VOLUME_DIALOG_IMPL_FILE" ]; then
    echo "Modifying VolumeDialogImpl.smali..."
    sudo awk 'f && $0=="    const/4 p0, 0x0"{$0="    const/4 p0, 0x1"; f=0} /^\.method private isLandscape\(\)Z$/{f=1} f && /^\.end method$/{f=0} {print}' "$VOLUME_DIALOG_IMPL_FILE" > tmp && mv tmp "$VOLUME_DIALOG_IMPL_FILE"
  else
    echo "Warning: VolumeDialogImpl.smali not found. Skipping modification."
  fi

  DOZE_SENSORS_PICKUP_CHECK_FILE="$DECOMPILED_DIR/classes_smali_output/com/android/systemui/doze/DozeSensors\$PickupCheck.smali"
  if [ -f "$DOZE_SENSORS_PICKUP_CHECK_FILE" ]; then
    echo "Modifying DozeSensors\$PickupCheck.smali..."
    sudo awk 'f && $0=="    const p1, 0x1fa2652"{$0="    const p1, 0x1fa265c"} /^\.method public constructor <init>\(Lcom\/android\/systemui\/doze\/DozeSensors;\)V$/{f=1} f && /^\.end method$/{f=0} {print}' "$DOZE_SENSORS_PICKUP_CHECK_FILE" > tmp && mv tmp "$DOZE_SENSORS_PICKUP_CHECK_FILE"
  else
    echo "Warning: DozeSensors\$PickupCheck.smali not found. Skipping modification."
  fi

  DOZE_MACHINE_STATE_FILE="$DECOMPILED_DIR/classes_smali_output/com/android/systemui/doze/DozeMachine\$State.smali"
  if [ -f "$DOZE_MACHINE_STATE_FILE" ]; then
    echo "Modifying DozeMachine\$State.smali..."
    sudo awk '/^\.method screenState\(Lcom\/android\/systemui\/statusbar\/phone\/DozeParameters;\)I$/ {in_method=1} in_method && /^[[:space:]]*const\/4 v1, 0x3[[:space:]]*$/ && !done {sub(/const\/4 v1, 0x3/, "const/4 v1, 0x2"); done=1} in_method && /^\.end method/ {in_method=0; done=0} {print}' "$DOZE_MACHINE_STATE_FILE" > tmp && mv tmp "$DOZE_MACHINE_STATE_FILE"
  else
    echo "Warning: DozeMachine\$State.smali not found. Skipping modification."
  fi

    java -jar "$ROM_ROOT/smali.jar" a "$DECOMPILED_DIR/classes_smali_output" -o "$DECOMPILED_DIR/classes.dex"
    if [ $? -ne 0 ]; then echo "Smali recompilation failed for OPSystemUI.apk classes.dex."; exit 1; fi
    sudo zip -d "$APK_PATH" classes.dex
    sudo zip -j "$APK_PATH" "$DECOMPILED_DIR/classes.dex"
  fi

  sudo zipalign -f -p 4 "$APK_PATH" "${APK_PATH}.aligned" && sudo mv "${APK_PATH}.aligned" "$APK_PATH"

  sudo rm -rf "$DECOMPILED_DIR"
  sudo chown 0:0 "$APK_PATH"
  sudo chmod 0644 "$APK_PATH"
  echo "OPSystemUI.apk classes.dex and classes2.dex patched and replaced."
fi
echo "OPSystemUI.apk modification complete."

# Modify Settings.apk (now in system_ext part of the merged system.img)
log_step 12.7 "Modifying Settings.apk in merged image"
SETTINGS_APK_DIR="${SYSTEM_MOUNT_POINT}/system_ext/priv-app/Settings"
SETTINGS_APK_PATH="$SETTINGS_APK_DIR/Settings.apk"
DECOMPILED_SETTINGS_DIR="${ROM_ROOT}/Settings_dex_patch_temp"

if [ ! -f "$SETTINGS_APK_PATH" ]; then
  echo "Error: Settings.apk not found at $SETTINGS_APK_PATH. Skipping Settings.apk modification."
else
  echo "Extracting classes2.dex from $SETTINGS_APK_PATH..."
  mkdir -p "$DECOMPILED_SETTINGS_DIR"
  unzip -o "$SETTINGS_APK_PATH" classes2.dex -d "$DECOMPILED_SETTINGS_DIR"
  if [ ! -f "$DECOMPILED_SETTINGS_DIR/classes2.dex" ]; then
    echo "Error: classes2.dex not found after extraction from Settings.apk."
    exit 1
  fi

  java -jar "$ROM_ROOT/baksmali.jar" d "$DECOMPILED_SETTINGS_DIR/classes2.dex" -o "$DECOMPILED_SETTINGS_DIR/classes2_smali_output"
  if [ $? -ne 0 ]; then echo "Baksmali decompilation failed for Settings.apk classes2.dex."; exit 1; fi

  OP_UTILS_FILE="$DECOMPILED_SETTINGS_DIR/classes2_smali_output/com/oneplus/settings/utils/OPUtils.smali"
  if [ -f "$OP_UTILS_FILE" ]; then
    echo "Modifying "$OP_UTILS_FILE"..."

    sudo awk '/\.method public static isSupportCustomFingerprint\(\)Z/ {in_method=1} in_method && /return v0/ && !inserted {print "    const/4 v0, 0x1"; print ""; inserted=1} {print} in_method && /\.end method/ {in_method=0; inserted=0}' "$OP_UTILS_FILE" > tmp && mv tmp "$OP_UTILS_FILE"
    
    if [ $? -ne 0 ]; then
      echo "Error: Smali modification for OP_FEATURE_SUPPORT_CUSTOM_FINGERPRINT failed."
    fi
    echo "Smali modification for OP_FEATURE_SUPPORT_CUSTOM_FINGERPRINT applied."

  else
    echo "Warning: OPUtils.smali not found at "$OP_UTILS_FILE". Skipping modification."
  fi

  echo "Applying Smali file replacement for OpCustomizeSettingsG2.smali..."

  TARGET_SMALI_DIR_SETTINGS="$DECOMPILED_SETTINGS_DIR/classes2_smali_output/com/oneplus/custom/utils"
  ORIGINAL_SMALI_FILE_SETTINGS="$TARGET_SMALI_DIR_SETTINGS/OpCustomizeSettingsG2.smali"
  NEW_SMALI_FILE_SETTINGS="${MY_G2_FOR_SETTINGS_DIR}/OpCustomizeSettingsG2.smali"

  if [ ! -d "$TARGET_SMALI_DIR_SETTINGS" ]; then
    echo "Error: Target Smali directory not found for Settings.apk: "$TARGET_SMALI_DIR_SETTINGS""
    echo "Please verify the 'smali_classesX' folder (e.g., smali_classes2) or the path 'com/oneplus/custom/utils' within Settings.apk's decompiled structure."
  else
    if [ -f "$ORIGINAL_SMALI_FILE_SETTINGS" ]; then
      echo "Deleting original OpCustomizeSettingsG2.smali: "$ORIGINAL_SMALI_FILE_SETTINGS""
      sudo rm "$ORIGINAL_SMALI_FILE_SETTINGS"
      if [ $? -ne 0 ]; then echo "Failed to delete original OpCustomizeSettingsG2.smali."; fi
    else
      echo "Original OpCustomizeSettingsG2.smali not found at "$ORIGINAL_SMALI_FILE_SETTINGS" (might be already deleted or path is wrong, proceeding)."
    fi

    if [ ! -f "$NEW_SMALI_FILE_SETTINGS" ]; then
      echo "Error: New OpCustomizeSettingsG2.smali not found at source: "$NEW_SMALI_FILE_SETTINGS""
      echo "Please ensure 'my_G2/OpCustomizeSettingsG2.smali' is in your repository and accessible."
    else
      echo "Copying new OpCustomizeSettingsG2.smali from "$NEW_SMALI_FILE_SETTINGS" to "$TARGET_SMALI_DIR_SETTINGS""
      sudo cp "$NEW_SMALI_FILE_SETTINGS" "$TARGET_SMALI_DIR_SETTINGS/"
      if [ $? -ne 0 ]; then echo "Failed to copy new OpCustomizeSettingsG2.smali."; fi
      echo "OpCustomizeSettingsG2.smali replaced successfully."
    fi
  fi
  echo "Smali file replacement complete."

  # Make the Settings account/member card use the India code path (same fix as patch_india.py).
  # OPMemberController asks the OnePlus gateway for the card data: with isIndia() false it calls
  # "setting.copywriting.get" (answers "api is circuit breaker"), with isIndia() true it calls
  # "member.app.copywriting.get" (alive). This removes the SW-type check in the two places that gate the card;
  # the check that com.oneplus.membership is installed stays.
  INDIA_SMALI_ROOT="$DECOMPILED_SETTINGS_DIR/classes2_smali_output"
  if python3 - "$INDIA_SMALI_ROOT" <<'PYEOF'
import sys, pathlib, re

root = pathlib.Path(sys.argv[1]) / "com/oneplus/settings"
targets = [
    (root / "OPMemberController.smali",  "isIndiaShow"),
    (root / "ui/OPMemberPreference.smali", "isIndia"),
]
call = ("    invoke-static {}, Lcom/oneplus/settings/utils/OPUtils;->isIndia()Z\n\n"
        "    move-result v0\n")
for f, name in targets:
    s = f.read_text()
    m = re.search(r"\.method private %s\(\)Z.*?\.end method" % name, s, re.S)
    assert m, f"{name} not found in {f}"
    body = m.group(0)
    if "india-patched" in body:
        print("already patched:", f.name); continue
    assert body.count(call) == 1, f"unexpected body in {f.name}.{name}"
    new = body.replace(call, "    # india-patched: ignore SW type, keep the membership-app check\n    const/4 v0, 0x1\n")
    f.write_text(s.replace(body, new))
    print("patched", f.name, name)
PYEOF
  then
    echo "Settings member card India path fix applied."
  else
    echo "Warning: Settings member card India path fix could not be applied. Skipping."
  fi

  # Settings account card from a small JSON file on GitHub Pages instead of the OnePlus gateway (same change as patch_card_site.py).
  # OPMemberController.onResume() fetches CARD_SITE_URL directly (no OnePlus account SDK / oauth), the reply
  # {"ret":"1","data":{"title","content","avatar","icon","benefitVersion"}} is read by the existing success() code,
  # saved in Settings' preferences (offline cache) and drawn by the existing card code.
  # The avatar link gets "?v=<benefitVersion>" appended: raise benefitVersion in card.json to make Settings load a replaced logo.
  CARD_SITE_URL="https://almostdead3.github.io/op-card-site/card.json"
  if python3 - "$INDIA_SMALI_ROOT" "$CARD_SITE_URL" <<'PYEOF'
import sys, re, pathlib

root = pathlib.Path(sys.argv[1])
url = sys.argv[2]
if not url.startswith("https://") or any(c in url for c in '"\\\n '):
    sys.exit("bad URL: %r" % url)

ctl = root / "com/oneplus/settings/OPMemberController.smali"
http = root / "com/oneplus/settings/utils/OPOkHttpUtils.smali"
for f in (ctl, http):
    if not f.exists():
        sys.exit("not found: %s" % f)
c = ctl.read_text(encoding="utf-8")
h = http.read_text(encoding="utf-8")
if "getDataAsyn" in c or "getDataAsyn" in h:
    print("already patched"); sys.exit(0)

# 1) getData(): POST to the gateway -> GET of the card file
old = "    invoke-virtual {p1, v0, v4, p0}, Lcom/oneplus/settings/utils/OPOkHttpUtils;->postDataAsyn(Ljava/lang/String;Ljava/util/Map;Lcom/oneplus/settings/utils/OPOkHttpUtils$NetCall;)V\n"
m = re.search(r"\.method private getData\(Ljava/lang/String;\)V.*?\.end method", c, re.S)
if not m or m.group(0).count(old) != 1:
    sys.exit("getData: gateway call not found exactly once - wrong Settings.apk?")
body = m.group(0)
new = ('    const-string v0, "%s"\n\n' % url +
       "    invoke-virtual {p1, v0, v4, p0}, Lcom/oneplus/settings/utils/OPOkHttpUtils;->getDataAsyn(Ljava/lang/String;Ljava/util/Map;Lcom/oneplus/settings/utils/OPOkHttpUtils$NetCall;)V\n")
c = c.replace(body, body.replace(old, new))

# 2) onResume(): skip the OnePlus account SDK, fetch the card directly
m = re.search(r"\.method public onResume\(\)V.*?\.end method", c, re.S)
if not m:
    sys.exit("onResume not found")
body = m.group(0)
pat = re.compile(r"    iget-object v0, p0, Lcom/oneplus/settings/OPMemberController;->mContext:Landroid/content/Context;\n\n"
                 r"    invoke-virtual \{v0\}, Landroid/content/Context;->getApplicationContext\(\)Landroid/content/Context;\n.*?"
                 r"Lcom/oneplus/accountsdk/auth/OPAuth;->getAuthToken\([^)]*\)V\n", re.S)
if len(pat.findall(body)) != 1:
    sys.exit("onResume: getAuthToken block not found exactly once - wrong Settings.apk?")
nb = pat.sub('    const-string v0, ""\n\n    invoke-direct {p0, v0}, Lcom/oneplus/settings/OPMemberController;->getData(Ljava/lang/String;)V\n', body)
c = c.replace(body, nb)

# 2b) success(): avatar link + "?v=" + benefitVersion (cache buster for a replaced logo)
m = re.search(r"\.method public success\(Lokhttp3/Call;Lokhttp3/Response;\)V.*?\.end method", c, re.S)
if not m:
    sys.exit("success() not found")
body = m.group(0)
rx = re.compile(r"(?P<lab>[ \t]*:goto_\d+\n)(?P<mid>(?:[ \t]*(?:\.line \d+)?\n)*)(?P<ins>[ \t]*new-instance v4, Ljava/util/HashMap;\n)")
if len(rx.findall(body)) != 1:
    i = body.find("Ljava/util/HashMap;")
    sys.stderr.write("success(): label + new HashMap not found exactly once (%d). Text around it:\n%s\n"
                     % (len(rx.findall(body)), repr(body[max(0, i - 400):i + 120])))
    sys.exit("success(): anchor not found exactly once - wrong Settings.apk?")
add = ("    invoke-static {v1}, Landroid/text/TextUtils;->isEmpty(Ljava/lang/CharSequence;)Z\n\n"
       "    move-result v4\n\n"
       "    if-nez v4, :card_noavatar\n\n"
       "    new-instance v4, Ljava/lang/StringBuilder;\n\n"
       "    invoke-direct {v4}, Ljava/lang/StringBuilder;-><init>()V\n\n"
       "    invoke-virtual {v4, v1}, Ljava/lang/StringBuilder;->append(Ljava/lang/String;)Ljava/lang/StringBuilder;\n\n"
       '    const-string v5, "?v="\n\n'
       "    invoke-virtual {v4, v5}, Ljava/lang/StringBuilder;->append(Ljava/lang/String;)Ljava/lang/StringBuilder;\n\n"
       "    invoke-virtual {v4, p1}, Ljava/lang/StringBuilder;->append(Ljava/lang/String;)Ljava/lang/StringBuilder;\n\n"
       "    invoke-virtual {v4}, Ljava/lang/StringBuilder;->toString()Ljava/lang/String;\n\n"
       "    move-result-object v1\n\n"
       "    :card_noavatar\n")
c = c.replace(body, rx.sub(lambda g: g.group("lab") + add + g.group("mid") + g.group("ins"), body))
ctl.write_text(c, encoding="utf-8")

# 3) OPOkHttpUtils: plain GET with the same callback wrapper as postDataAsyn
h = h.rstrip("\n") + '''

.method public getDataAsyn(Ljava/lang/String;Ljava/util/Map;Lcom/oneplus/settings/utils/OPOkHttpUtils$NetCall;)V
    .locals 1
    .annotation system Ldalvik/annotation/Signature;
        value = {
            "(",
            "Ljava/lang/String;",
            "Ljava/util/Map<",
            "Ljava/lang/String;",
            "Ljava/lang/String;",
            ">;",
            "Lcom/oneplus/settings/utils/OPOkHttpUtils$NetCall;",
            ")V"
        }
    .end annotation

    new-instance v0, Lokhttp3/Request$Builder;

    invoke-direct {v0}, Lokhttp3/Request$Builder;-><init>()V

    invoke-virtual {v0, p1}, Lokhttp3/Request$Builder;->url(Ljava/lang/String;)Lokhttp3/Request$Builder;

    invoke-virtual {v0}, Lokhttp3/Request$Builder;->build()Lokhttp3/Request;

    move-result-object p1

    iget-object p2, p0, Lcom/oneplus/settings/utils/OPOkHttpUtils;->mOkHttpClient:Lokhttp3/OkHttpClient;

    invoke-virtual {p2, p1}, Lokhttp3/OkHttpClient;->newCall(Lokhttp3/Request;)Lokhttp3/Call;

    move-result-object p1

    new-instance p2, Lcom/oneplus/settings/utils/OPOkHttpUtils$1;

    invoke-direct {p2, p0, p3}, Lcom/oneplus/settings/utils/OPOkHttpUtils$1;-><init>(Lcom/oneplus/settings/utils/OPOkHttpUtils;Lcom/oneplus/settings/utils/OPOkHttpUtils$NetCall;)V

    invoke-interface {p1, p2}, Lokhttp3/Call;->enqueue(Lokhttp3/Callback;)V

    return-void
.end method
'''
http.write_text(h, encoding="utf-8")
print("patched", ctl.name, http.name, "->", url)
PYEOF
  then
    echo "Settings GitHub card patch applied."
  else
    echo "Warning: Settings GitHub card patch could not be applied. Skipping."
  fi

  # After patch, recompile and reinsert classes2.dex
  java -jar "$ROM_ROOT/smali.jar" a "$DECOMPILED_SETTINGS_DIR/classes2_smali_output" -o "$DECOMPILED_SETTINGS_DIR/classes2.dex"
  if [ $? -ne 0 ]; then echo "Smali recompilation failed for Settings.apk classes2.dex."; exit 1; fi

  sudo zip -d "$SETTINGS_APK_PATH" classes2.dex
  sudo zip -j "$SETTINGS_APK_PATH" "$DECOMPILED_SETTINGS_DIR/classes2.dex"

  # Fix misaligned "Google" row in Settings, built the same way as the working separate GitHub workflow:
  # the updated Play services gives its Settings tile the key "top_level_google", but the ROM only gives
  # the card layout to keys containing "com.google.android.gms.app.settings". Make the check accept both.
  # apktool is used only to compile a fresh classes.dex. That single dex is put into a copy of the current
  # Settings.apk (everything else stays untouched) and the result is zipaligned.
  GTF_DIR="${ROM_ROOT}/Settings_gtf_temp"
  rm -rf "$GTF_DIR"
  mkdir -p "$GTF_DIR/dexout" "$GTF_DIR/out"
  sudo cp "$SETTINGS_APK_PATH" "$GTF_DIR/Settings.apk"
  sudo chown "$(id -u):$(id -g)" "$GTF_DIR/Settings.apk"
  if (cd "$GTF_DIR" && apktool d -r -f Settings.apk -o src_nores); then
    GTF_FILE=$(find "$GTF_DIR/src_nores" -name DashboardFragment.smali | head -n 1)
    if [ -z "$GTF_FILE" ]; then
      echo "Warning: DashboardFragment.smali not found. Skipping Google tile layout fix."
    elif python3 - "$GTF_FILE" <<'PYEOF'
import re, sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
if "cond_gms_card" in s:
    print("Already patched.")
    sys.exit(1)
pat = re.compile(
    r'(?P<i>[ ]+)const-string (?P<c>v\d+), "com\.google\.android\.gms\.app\.settings"\n'
    r'\n?[ ]+invoke-virtual \{(?P<k>v\d+), (?P=c)\}, Ljava/lang/String;->contains\(Ljava/lang/CharSequence;\)Z\n'
    r'\n?[ ]+move-result (?P<r>v\d+)\n'
    r'\n?[ ]+if-eqz (?P=r), (?P<l>:\w+)\n')
m = list(pat.finditer(s))
if len(m) != 1:
    print("Pattern found %d times (expected 1)." % len(m))
    sys.exit(1)
m = m[0]
i, c, k, r, l = m.group("i"), m.group("c"), m.group("k"), m.group("r"), m.group("l")
new = (
    i + 'const-string ' + c + ', "com.google.android.gms.app.settings"\n\n'
    + i + 'invoke-virtual {' + k + ', ' + c + '}, Ljava/lang/String;->contains(Ljava/lang/CharSequence;)Z\n\n'
    + i + 'move-result ' + c + '\n\n'
    + i + 'if-nez ' + c + ', :cond_gms_card\n\n'
    + i + 'const-string ' + c + ', "top_level_google"\n\n'
    + i + 'invoke-virtual {' + k + ', ' + c + '}, Ljava/lang/String;->contains(Ljava/lang/CharSequence;)Z\n\n'
    + i + 'move-result ' + r + '\n\n'
    + i + 'if-eqz ' + r + ', ' + l + '\n\n'
    + i + ':cond_gms_card\n'
)
s = s[:m.start()] + new + s[m.end():]
open(p, "w", encoding="utf-8").write(s)
print("Patched.")
PYEOF
    then
      # which dex holds this class? smali/ = classes.dex, smali_classesN/ = classesN.dex
      GTF_DEX=classes.dex
      case "$GTF_FILE" in
        */smali_classes*/*)
          GTF_DEX="classes$(echo "$GTF_FILE" | sed -E 's|.*/smali_classes([0-9]+)/.*|\1|').dex"
          ;;
      esac
      if (cd "$GTF_DIR" && apktool b src_nores -o patched.apk) && unzip -o -q "$GTF_DIR/patched.apk" "$GTF_DEX" -d "$GTF_DIR/dexout"; then
        cp "$GTF_DIR/Settings.apk" "$GTF_DIR/base.apk"
        (cd "$GTF_DIR/dexout" && zip -0 ../base.apk "$GTF_DEX")
        zipalign -p -f 4 "$GTF_DIR/base.apk" "$GTF_DIR/out/Settings.apk"
        sudo cp "$GTF_DIR/out/Settings.apk" "$SETTINGS_APK_PATH"
        echo "Settings.apk patched (Google tile layout fix, built like the GitHub workflow)."
      else
        echo "Warning: apktool build failed. Skipping Google tile layout fix."
      fi
    else
      echo "Warning: Google tile layout pattern not found in DashboardFragment.smali. Skipping fix."
    fi
  else
    echo "Warning: apktool decode of Settings.apk failed. Skipping Google tile layout fix."
  fi
  rm -rf "$GTF_DIR"

  sudo rm -rf "$DECOMPILED_SETTINGS_DIR"
  sudo chown 0:0 "$SETTINGS_APK_PATH"
  sudo chmod 0644 "$SETTINGS_APK_PATH"
  echo "Settings.apk classes2.dex patched and replaced."
fi
echo "Settings.apk modification complete."

# --- Replace only OPFaceUnlock.apk and lib/arm64 content in system/system/priv-app/OPFaceUnlock ---
log_step 12.7.1 "Replace OPFaceUnlock.apk and lib/arm64 content in system/system/priv-app/OPFaceUnlock"
# --- replace OPFaceUnlock.apk and lib/arm64 in system/system/priv-app/OPFaceUnlock ---
OPFACEUNLOCK_TARGET_DIR="${SYSTEM_MOUNT_POINT}/system/priv-app/OPFaceUnlock"
OPFACEUNLOCK_SOURCE_APK="${ROM_ROOT}/OPFaceUnlock/OPFaceUnlock.apk"
OPFACEUNLOCK_SOURCE_LIB_ARM64="${ROM_ROOT}/OPFaceUnlock/lib/arm64"

# 1. Delete only the APK, not the folder
if [ -f "$OPFACEUNLOCK_TARGET_DIR/OPFaceUnlock.apk" ]; then
    sudo rm "$OPFACEUNLOCK_TARGET_DIR/OPFaceUnlock.apk"
fi

# 2. Copy the new APK
if [ -f "$OPFACEUNLOCK_SOURCE_APK" ]; then
    sudo cp "$OPFACEUNLOCK_SOURCE_APK" "$OPFACEUNLOCK_TARGET_DIR/"
    sudo chown 0:0 "$OPFACEUNLOCK_TARGET_DIR/OPFaceUnlock.apk"
    sudo chmod 0644 "$OPFACEUNLOCK_TARGET_DIR/OPFaceUnlock.apk"
else
    echo "Error: Source OPFaceUnlock.apk not found at $OPFACEUNLOCK_SOURCE_APK"
fi

# 3. Ensure lib/arm64 structure exists and set permissions
TARGET_LIB_DIR="$OPFACEUNLOCK_TARGET_DIR/lib/arm64"
sudo mkdir -p "$TARGET_LIB_DIR"
sudo chown 0:0 "$OPFACEUNLOCK_TARGET_DIR/lib"
sudo chmod 0755 "$OPFACEUNLOCK_TARGET_DIR/lib"
sudo chown 0:0 "$TARGET_LIB_DIR"
sudo chmod 0755 "$TARGET_LIB_DIR"

# 4. Copy all files from source lib/arm64 to target lib/arm64
if [ -d "$OPFACEUNLOCK_SOURCE_LIB_ARM64" ]; then
    sudo cp -a "$OPFACEUNLOCK_SOURCE_LIB_ARM64/." "$TARGET_LIB_DIR/"
    sudo chown 0:0 "$TARGET_LIB_DIR"
    sudo chown 0:0 "$TARGET_LIB_DIR"/*
    sudo chmod 0644 "$TARGET_LIB_DIR"/*
else
    echo "Error: Source lib/arm64 folder not found at $OPFACEUNLOCK_SOURCE_LIB_ARM64"
fi

echo "OPFaceUnlock.apk and lib/arm64 files replaced and permissions set."

# --- Step: Preparing for op1.img ---
log_step 12.7.2 "Prepare for op1.img"
# --- New Paths for op1.img operations (including raw conversion) ---
OP1_IMG_URL="https://github.com/almostdead2/OnePlus-ops-extractor/releases/download/auto-op1img-20250626-131543/op1.img" # <--- IMPORTANT: Replace with the actual URL
OP1_IMG_PATH="${ROM_ROOT}/op1.img"
OP1_RAW_IMG_PATH="${ROM_ROOT}/op1.raw.img" # Path for the converted raw image
OP1_MOUNT_POINT="${ROM_ROOT}/op1_mount_point"
# Variable to store the loop device for op1.raw.img, initialized as empty
OP1_LOOP_DEV=""
SIM2IMG_TOOL_PATH="${ROM_ROOT}/simg2img"

chmod +x "$SIM2IMG_TOOL_PATH"

# Set LD_LIBRARY_PATH to include your repo's 'lib' directory
export LD_LIBRARY_PATH="${ROM_ROOT}/lib:$LD_LIBRARY_PATH"
echo "LD_LIBRARY_PATH set to: $LD_LIBRARY_PATH" # Optional: for debugging

# --- Step: Download op1.img ---
log_step 12.8 "Downloading op1.img to repo root" # Adjust step number as needed
echo "Downloading op1.img from $OP1_IMG_URL to $OP1_IMG_PATH..."
wget -q "$OP1_IMG_URL" -O "$OP1_IMG_PATH" || {
    echo "Error: Failed to download op1.img from $OP1_IMG_URL."
    echo "Please ensure the URL is correct and accessible."
    exit 1
}
if [ ! -f "$OP1_IMG_PATH" ]; then
    echo "Error: op1.img not found after download. Download might have failed or file is empty."
    exit 1
fi
echo "op1.img downloaded to $OP1_IMG_PATH."
echo ""

# --- Step: Convert op1.img (sparse) to raw image ---
log_step 12.8.1 "Converting op1.img to raw image" # Original step, just re-numbered
if [ ! -f "$SIM2IMG_TOOL_PATH" ]; then
    echo "Error: simg2img tool not found at $SIM2IMG_TOOL_PATH. Please ensure it's present and executable."
    exit 1
fi
echo "Converting sparse op1.img to op1.raw.img..."
"${SIM2IMG_TOOL_PATH}" "$OP1_IMG_PATH" "$OP1_RAW_IMG_PATH" || { echo "Error: simg2img conversion failed for op1.img. Ensure op1.img is a valid sparse image."; exit 1; }
echo "op1.img converted to op1.raw.img."
echo ""

# --- Step: Mount op1.raw.img ---
log_step 12.8.2 "Mounting op1.raw.img"
# Using your existing mount_image function for consistency
# Now mounting the converted raw image: op1.raw.img
OP1_LOOP_DEV=$(mount_image "$OP1_RAW_IMG_PATH" "$OP1_MOUNT_POINT" "ro") || { echo "Error: Failed to mount op1.raw.img using mount_image."; exit 1; }
echo "op1.raw.img mounted to $OP1_MOUNT_POINT using loop device $OP1_LOOP_DEV."
echo ""

# --- Step: Modify Bootanimation and Copy op1 Folder ---
log_step 12.8.3 "Replacing bootanimation.zip and copying op1 folder contents"
echo "Replacing system/product/media/bootanimation.zip..."
sudo cp -f "${OP1_MOUNT_POINT}/bootanimation/bootanimation.zip" "${SYSTEM_MOUNT_POINT}/product/media/bootanimation.zip" || { echo "Error: Failed to replace bootanimation.zip."; exit 1; }
echo "bootanimation.zip replaced."

echo "Creating system/system/op1 folder and copying contents from op1 mount..."
sudo mkdir -p "${SYSTEM_MOUNT_POINT}/system/op1" || { echo "Error: Failed to create system/system/op1 directory."; exit 1; }
# Copy everything from op1 (mount) folder to system/system/op1
sudo cp -a "${OP1_MOUNT_POINT}/"* "${SYSTEM_MOUNT_POINT}/system/op1/" || { echo "Error: Failed to copy contents from op1 mount to system/system/op1."; exit 1; }
echo "Contents from op1 mount copied to system/system/op1."
echo ""

# --- Cleanup for op1.img and op1.raw.img ---
# Unmount op1.raw.img if mounted
if mountpoint -q "$OP1_MOUNT_POINT"; then
    log_step 12.8.4 "Unmounting op1.raw.img"
    sudo umount "$OP1_MOUNT_POINT" || echo "Warning: Failed to unmount $OP1_MOUNT_POINT."
fi
# Detach loop device if one was created for op1.raw.img
if [ -n "$OP1_LOOP_DEV" ] && [ -b "$OP1_LOOP_DEV" ]; then
    log_step 12.8.5 "Detaching loop device $OP1_LOOP_DEV"
    sudo losetup -d "$OP1_LOOP_DEV" || echo "Warning: Failed to detach loop device $OP1_LOOP_DEV."
fi
# Remove op1 mount point directory
sudo rm -rf "$OP1_MOUNT_POINT"
# Remove op1.raw.img (the converted raw image)
sudo rm -f "$OP1_RAW_IMG_PATH"
# Remove the original downloaded sparse op1.img
sudo rm -f "$OP1_IMG_PATH" # <--- ADD THIS LINE if you want to remove the sparse op1.img

# --- Unmount the modified system.img ---
log_step 13 "Unmounting the modified system.img" # New step
unmount_image "$SYSTEM_MOUNT_POINT" "$SYSTEM_LOOP_DEV"
echo "Modified system.img unmounted."
echo ""

# --- Prepare Reserve Partition and Create Image ---
log_step 14 "Preparing Reserve Partition and Creating Image"
# Ensure make_ext4fs is executable from current directory
chmod +x make_ext4fs
# Add the current directory to PATH so make_ext4fs can be found
export PATH="$(pwd):$PATH"
# Note: make_ext4fs is not used for reserve_new.img creation in this section anymore.

# IMPORTANT: The script currently unmounts the system.img at log_step 13.
# For Step 14 to work, the system.img (the main one we've been modifying) needs to be mounted again.
log_step 14.0 "Re-mounting the modified system.img for reserve partition creation"
SYSTEM_IMG_PATH="firmware_images/system.img" # This is the main, modified system.img
SYSTEM_MOUNT_POINT="system_mount_point" # Re-use this mount point

SYSTEM_LOOP_DEV=$(mount_image "$SYSTEM_IMG_PATH" "$SYSTEM_MOUNT_POINT" "") # "" for read-write
if [ $? -ne 0 ]; then echo "Failed to re-mount system.img for reserve partition. Exiting."; exit 1; fi
echo "Modified system.img re-mounted to "$SYSTEM_MOUNT_POINT"."

TEMP_RESERVE_DIR_FOR_IMG_CREATION="${ROM_ROOT}/reserve_temp_staging" # Temporary directory to stage reserve contents

echo "1. Copying contents from original reserve directory (${SYSTEM_MOUNT_POINT}/system/reserve) to temporary staging directory "$TEMP_RESERVE_DIR_FOR_IMG_CREATION"..."
sudo mkdir -p "$TEMP_RESERVE_DIR_FOR_IMG_CREATION"
if [ -d "${SYSTEM_MOUNT_POINT}/system/reserve" ]; then
  sudo cp -r "${SYSTEM_MOUNT_POINT}/system/reserve"/* "$TEMP_RESERVE_DIR_FOR_IMG_CREATION/"
  echo "   Contents copied to "$TEMP_RESERVE_DIR_FOR_IMG_CREATION"."
else
  echo "   Warning: Original reserve directory (${SYSTEM_MOUNT_POINT}/system/reserve) not found. Proceeding assuming "$TEMP_RESERVE_DIR_FOR_IMG_CREATION" is already populated."
  echo "   Ensure your apps are copied to "$TEMP_RESERVE_DIR_FOR_IMG_CREATION" by an earlier step if needed."
fi

# --- Step: Copy apps from opproduct.img, delete specific reserve folders, copy By_3rd_RoamingAppIndia to reserve staging, and create symlink ---

OPPRODUCT_IMG_PATH="firmware_images/opproduct.img"
OPPRODUCT_MOUNT_POINT="opproduct_mount_point"
OPPRODUCT_LOOP_DEV=""

if [ -f "$OPPRODUCT_IMG_PATH" ]; then
    OPPRODUCT_LOOP_DEV=$(mount_image "$OPPRODUCT_IMG_PATH" "$OPPRODUCT_MOUNT_POINT" "ro")

    # Copy opproduct/app/* to system/product/app/
    if [ -d "$OPPRODUCT_MOUNT_POINT/app" ]; then
        sudo mkdir -p "${SYSTEM_MOUNT_POINT}/product/app"
        sudo cp -a "$OPPRODUCT_MOUNT_POINT/app/." "${SYSTEM_MOUNT_POINT}/product/app/"
    fi

    # Copy opproduct/priv-app/* to system/product/priv-app/
    if [ -d "$OPPRODUCT_MOUNT_POINT/priv-app" ]; then
        sudo mkdir -p "${SYSTEM_MOUNT_POINT}/product/priv-app"
        sudo cp -a "$OPPRODUCT_MOUNT_POINT/priv-app/." "${SYSTEM_MOUNT_POINT}/product/priv-app/"
    fi

    # Copy By_3rd_RoamingAppIndia from opproduct/reserve/ to TEMP_RESERVE_DIR_FOR_IMG_CREATION and set permissions
    if [ -d "$OPPRODUCT_MOUNT_POINT/reserve" ]; then
        echo "Copying reserve from opproduct.img to $TEMP_RESERVE_DIR_FOR_IMG_CREATION..."
        sudo cp -a "$OPPRODUCT_MOUNT_POINT/reserve"/* "$TEMP_RESERVE_DIR_FOR_IMG_CREATION/"
        echo "copied reserve from opproduct.img successfully."
    fi

    unmount_image "$OPPRODUCT_MOUNT_POINT" "$OPPRODUCT_LOOP_DEV"
fi

sudo rm -rf "$TEMP_RESERVE_DIR_FOR_IMG_CREATION/OPSports" "$TEMP_RESERVE_DIR_FOR_IMG_CREATION/By_3rd_EpicGamesIndia"

# --- Add PDFViewer (always the latest release of almostdead3/PDFViewer) to reserve ---
echo "Downloading latest PDFViewer.apk from almostdead3/PDFViewer releases..."
gh release download --repo almostdead3/PDFViewer --pattern "PDFViewer.apk" --clobber
if [ ! -f "PDFViewer.apk" ]; then echo "Error: PDFViewer.apk download failed."; exit 1; fi
sudo mkdir -p "$TEMP_RESERVE_DIR_FOR_IMG_CREATION/PDFViewer"
sudo mv PDFViewer.apk "$TEMP_RESERVE_DIR_FOR_IMG_CREATION/PDFViewer/PDFViewer.apk"
echo "PDFViewer added to reserve."

# --- Add GCam (always the latest release of almostdead3/patch-gcam) to reserve ---
echo "Downloading latest GCam.apk from almostdead3/patch-gcam releases..."
gh release download --repo almostdead3/patch-gcam --pattern "GCam.apk" --clobber
if [ ! -f "GCam.apk" ]; then echo "Error: GCam.apk download failed."; exit 1; fi
sudo mkdir -p "$TEMP_RESERVE_DIR_FOR_IMG_CREATION/GCam"
sudo mv GCam.apk "$TEMP_RESERVE_DIR_FOR_IMG_CREATION/GCam/GCam.apk"
echo "GCam added to reserve."

echo "2. Setting permissions for files and folders in temporary staging directory "$TEMP_RESERVE_DIR_FOR_IMG_CREATION"..."
sudo chown -R 1004:1004 "$TEMP_RESERVE_DIR_FOR_IMG_CREATION"
find "$TEMP_RESERVE_DIR_FOR_IMG_CREATION" -type d -exec sudo chmod 0775 {} +
echo "   Directory permissions set to 0775."
find "$TEMP_RESERVE_DIR_FOR_IMG_CREATION" -name "*.apk" -type f -exec sudo chmod 0664 {} +
echo "   APK file permissions set to 0664."
echo "   Permissions set for "$TEMP_RESERVE_DIR_FOR_IMG_CREATION"."
find "$TEMP_RESERVE_DIR_FOR_IMG_CREATION" -name "*.so" -type f -exec sudo chmod 0664 {} +
echo "   .so file permissions set to 0664."
echo "   Permissions set for "$TEMP_RESERVE_DIR_FOR_IMG_CREATION"."

# Define paths for /cust mount point and symlinks, which are relative to the mounted system.img
CUST_MOUNTPOINT_DIR="${SYSTEM_MOUNT_POINT}/cust"
SYMLINK_TARGET_DIR="${SYSTEM_MOUNT_POINT}/system/reserve"

echo "3. Preparing "$CUST_MOUNTPOINT_DIR" (empty mount point) in system.img..."
sudo mkdir -p "$CUST_MOUNTPOINT_DIR"
sudo rm -rf "$CUST_MOUNTPOINT_DIR"/* # Ensure it's empty
echo "   Mount point directory "$CUST_MOUNTPOINT_DIR" prepared as empty."

echo "4. Creating symlinks in "$SYMLINK_TARGET_DIR" pointing to "$CUST_MOUNTPOINT_DIR"..."
sudo mkdir -p "$SYMLINK_TARGET_DIR"
sudo rm -rf "$SYMLINK_TARGET_DIR"/* # Clear existing symlinks/contents

find "$TEMP_RESERVE_DIR_FOR_IMG_CREATION" -maxdepth 1 -mindepth 1 -type d | while read -r app_folder_path; do
    dirname=$(basename "$app_folder_path")
    # MODIFICATION: Changed symlink target to /cust/$dirname
    sudo ln -s "/cust/$dirname" "$SYMLINK_TARGET_DIR/$dirname"
    if [ $? -ne 0 ]; then
      echo "   Warning: Failed to create symlink for directory "$dirname". This might cause issues if the app relies on it."
    fi
done
echo "   Folder symlinks created in "$SYMLINK_TARGET_DIR"."

# --- NEW STEPS FOR RESERVE_NEW.IMG CREATION AS PER USER'S REQUEST ---
RESERVE_IMG_SIZE_MB=830 # As specified by user (830MB)
RESERVE_NEW_IMG_NAME="reserve_new.img"
RESERVE_NEW_IMG_PATH="${ROM_ROOT}/${RESERVE_NEW_IMG_NAME}"
RESERVE_NEW_MOUNT_POINT="${ROM_ROOT}/reserve_new_mount_point"

echo "5. Creating empty normal/raw "$RESERVE_NEW_IMG_NAME" (Size: "$RESERVE_IMG_SIZE_MB" MB)..."
dd if=/dev/zero of="$RESERVE_NEW_IMG_PATH" bs=1M count="$RESERVE_IMG_SIZE_MB"
if [ $? -ne 0 ]; then echo "Error: Failed to create empty file for "$RESERVE_NEW_IMG_NAME"."; exit 1; fi

sudo mkfs.ext4 -L cust "$RESERVE_NEW_IMG_PATH"
if [ $? -ne 0 ]; then echo "Error: Failed to format "$RESERVE_NEW_IMG_NAME" as ext4."; exit 1; fi

sudo tune2fs -c0 -i0 "$RESERVE_NEW_IMG_PATH"
if [ $? -ne 0 ]; then echo "Error: Failed to disable automatic filesystem checks for "$RESERVE_NEW_IMG_NAME"."; exit 1; fi
echo ""$RESERVE_NEW_IMG_NAME" created and formatted."

echo "6. Mounting "$RESERVE_NEW_IMG_NAME" to "$RESERVE_NEW_MOUNT_POINT"..."
RESERVE_NEW_LOOP_DEV=$(mount_image "$RESERVE_NEW_IMG_PATH" "$RESERVE_NEW_MOUNT_POINT" "") # "" for read-write
if [ $? -ne 0 ]; then echo "Failed to mount "$RESERVE_NEW_IMG_NAME". Exiting."; exit 1; fi
echo ""$RESERVE_NEW_IMG_NAME" mounted to "$RESERVE_NEW_MOUNT_POINT"."

echo "7. Copying contents from temporary staging directory "$TEMP_RESERVE_DIR_FOR_IMG_CREATION" to mounted "$RESERVE_NEW_MOUNT_POINT"..."
sudo cp -a "$TEMP_RESERVE_DIR_FOR_IMG_CREATION/." "$RESERVE_NEW_MOUNT_POINT/"
if [ $? -ne 0 ]; then echo "Error: Failed to copy contents to mounted "$RESERVE_NEW_IMG_NAME"."; exit 1; fi
echo "Contents copied successfully to "$RESERVE_NEW_MOUNT_POINT"."

echo "8. Syncing and unmounting "$RESERVE_NEW_MOUNT_POINT"..."
unmount_image "$RESERVE_NEW_MOUNT_POINT" "$RESERVE_NEW_LOOP_DEV"
echo ""$RESERVE_NEW_IMG_NAME" unmounted."
# --- END NEW STEPS FOR RESERVE_NEW.IMG CREATION ---

echo "9. Cleaning up temporary staging directory "$TEMP_RESERVE_DIR_FOR_IMG_CREATION"..."
sudo rm -rf "$TEMP_RESERVE_DIR_FOR_IMG_CREATION"
echo "Temporary staging directory cleaned."

echo "All reserve partition preparation and image creation steps complete."
echo ""

# --- Step: Rename Reserve Image ---
log_step 15 "Renaming Reserve Image" # Renamed from 15
OLD_IMG_PATH="${ROM_ROOT}/reserve_new.img"
NEW_IMG_PATH="${ROM_ROOT}/reserve.img"

echo "Renaming "$OLD_IMG_PATH" to "$NEW_IMG_PATH"..."
if [ -f "$OLD_IMG_PATH" ]; then
  sudo mv "$OLD_IMG_PATH" "$NEW_IMG_PATH"
  echo "Image successfully renamed."
else
  echo "Error: "$OLD_IMG_PATH" not found for renaming. Ensure the previous step created it correctly."
  unmount_image "$SYSTEM_MOUNT_POINT" "$SYSTEM_LOOP_DEV" # Clean up
  exit 1
fi
echo ""

# --- Step 15.5: Restore original SELinux labels on files the script replaced/created ---
# Must run BEFORE step 16's unmount (system image still mounted read-write).
log_step 15.5 "Restoring original SELinux labels (saved in step 11.1)"
sudo python3 - "$SYSTEM_MOUNT_POINT" "$ORIGINAL_LABELS_FILE" <<'PYEOF'
import os, sys, json
root, saved = sys.argv[1], sys.argv[2]
labels = json.load(open(saved))
ATTR = "security.selinux"

def has_label(p):
    try:
        os.getxattr(p, ATTR, follow_symlinks=False); return True
    except OSError:
        return False

def setlab(p, ctx):
    os.setxattr(p, ATTR, ctx.encode() + b"\0", follow_symlinks=False)

# 1) Put the original label back on every file that lost it (replaced/recreated files)
restored = 0
for rel, ctx in labels.items():
    p = os.path.join(root, rel)
    if os.path.lexists(p) and not has_label(p):
        setlab(p, ctx.rstrip("\0")); restored += 1
        print("  restored original label:", rel, "->", ctx.rstrip("\0"))
print("Restored %d label(s) from the original system." % restored)

# 2) Files that did NOT exist in the original (new files): same labels as the manual build
S = "u:object_r:system_file:s0"
def fallback(path, ctx, recursive=False):
    if not os.path.lexists(path):
        return
    todo = [path]
    if recursive and os.path.isdir(path) and not os.path.islink(path):
        for d, ds, fs in os.walk(path):
            todo += [os.path.join(d, n) for n in ds + fs]
    n = 0
    for q in todo:
        if not has_label(q):
            setlab(q, ctx); n += 1
    if n:
        print("  new-file label (%d): %s -> %s" % (n, path, ctx))

sysd = os.path.join(root, "system")
fallback(os.path.join(sysd, "bin/init"), "u:object_r:init_exec:s0")
for f in ["build.prop", "framework/services.jar",
          "usr/keylayout/uinput-fpc.kl", "usr/keylayout/uinput-goodix.kl"]:
    fallback(os.path.join(sysd, f), S)
fallback(os.path.join(sysd, "priv-app/OPFaceUnlock"), S, recursive=True)
fallback(os.path.join(sysd, "op1"), S, recursive=True)
res = os.path.join(sysd, "reserve")
if os.path.isdir(res):
    for n in os.listdir(res):
        fallback(os.path.join(res, n), S)
fallback(os.path.join(root, "cust"), "u:object_r:rootfs:s0", recursive=True)
for f in ["system_ext/priv-app/OPSystemUI/OPSystemUI.apk",
          "system_ext/priv-app/Settings/Settings.apk",
          "system_ext/app/OPWallpaperResources/OPWallpaperResources.apk"]:
    fallback(os.path.join(root, f), S)
PYEOF
echo ""

# --- Proposed Step 9: Final sync and unmount system_new.img ---
log_step 16 "Final sync and unmount of modified system.img" # Renamed from 16

unmount_image "$SYSTEM_MOUNT_POINT" "$SYSTEM_LOOP_DEV"
echo "system.img unmounted and synced."
echo ""

# --- NEW Step: Resize and copy system.img content to system_test.img ---
log_step 16.1 "Resizing and copying system.img to a new image"

SYSTEM_TEST_IMG_NAME="system_test.img"
SYSTEM_TEST_IMG_SIZE_BYTES=3072 # 3GB as requested
SYSTEM_TEST_MOUNT_POINT="system_test"
SYSTEM_MOUNT_POINT="system_temp_mount" # Temporary mount point for the original system.img

echo "Creating empty "$SYSTEM_TEST_IMG_NAME" with size "$SYSTEM_TEST_IMG_SIZE_BYTES" bytes."
dd if=/dev/zero of="$SYSTEM_TEST_IMG_NAME" bs=1M count="$SYSTEM_TEST_IMG_SIZE_BYTES"
if [ $? -ne 0 ]; then echo "Error: Failed to create empty file for system_test.img."; exit 1; fi

sudo mkfs.ext4 -L system "$SYSTEM_TEST_IMG_NAME"
if [ $? -ne 0 ]; then echo "Error: Failed to format "$SYSTEM_TEST_IMG_NAME" as ext4."; exit 1; fi

sudo tune2fs -c0 -i0 "$SYSTEM_TEST_IMG_NAME"
if [ $? -ne 0 ]; then echo "Error: Failed to disable automatic filesystem checks for system_test.img."; exit 1; fi

echo ""$SYSTEM_TEST_IMG_NAME" created."

# Mount system_test.img (read-write)
SYSTEM_TEST_LOOP_DEV=$(mount_image "$SYSTEM_TEST_IMG_NAME" "$SYSTEM_TEST_MOUNT_POINT" "")
if [ $? -ne 0 ]; then echo "Failed to mount "$SYSTEM_TEST_IMG_NAME". Exiting."; exit 1; fi
echo ""$SYSTEM_TEST_IMG_NAME" mounted to "$SYSTEM_TEST_MOUNT_POINT"."

# Mount original system.img (read-only)
SYSTEM_IMG_PATH="firmware_images/system.img"
SYSTEM_LOOP_DEV=$(mount_image "$SYSTEM_IMG_PATH" "$SYSTEM_MOUNT_POINT" "ro")
if [ $? -ne 0 ]; then echo "Failed to mount "$SYSTEM_IMG_PATH". Exiting."; exit 1; fi
echo ""$SYSTEM_IMG_PATH" mounted to "$SYSTEM_MOUNT_POINT"."

echo "Copying contents from "$SYSTEM_MOUNT_POINT" to "$SYSTEM_TEST_MOUNT_POINT"..."
sudo cp -a "$SYSTEM_MOUNT_POINT/." "$SYSTEM_TEST_MOUNT_POINT/"
if [ $? -ne 0 ]; then echo "Error: Failed to copy contents from "$SYSTEM_IMG_PATH" to "$SYSTEM_TEST_IMG_NAME"."; exit 1; fi
echo "Contents copied successfully."

echo "Syncing and unmounting "$SYSTEM_MOUNT_POINT"..."
unmount_image "$SYSTEM_MOUNT_POINT" "$SYSTEM_LOOP_DEV"
echo ""$SYSTEM_IMG_PATH" unmounted."

echo "Syncing and unmounting "$SYSTEM_TEST_MOUNT_POINT"..."
unmount_image "$SYSTEM_TEST_MOUNT_POINT" "$SYSTEM_TEST_LOOP_DEV"
echo ""$SYSTEM_TEST_IMG_NAME" unmounted."

echo "Deleting original system.img..."
sudo rm -f "$SYSTEM_IMG_PATH"
echo "Original system.img deleted."

echo "Renaming "$SYSTEM_TEST_IMG_NAME" to system.img..."
sudo mv "$SYSTEM_TEST_IMG_NAME" "$SYSTEM_IMG_PATH"
echo "system_test.img renamed to system.img."
echo ""

# --- NEW Step: Make system.img sparse ---
log_step 16.2 "Converting system.img to sparse image"

IMG2SIMG_PATH="${ROM_ROOT}/img2simg" # Path to img2simg in the current GitHub repo

if [ ! -f "$IMG2SIMG_PATH" ]; then
  echo "Error: img2simg not found at "$IMG2SIMG_PATH". Ensure it is in your repository root."
  exit 1
fi

chmod +x "$IMG2SIMG_PATH"
echo "Running img2simg to convert system.img to sparse format..."

# Set LD_LIBRARY_PATH to include your repo's 'lib' directory
export LD_LIBRARY_PATH="${ROM_ROOT}/lib:$LD_LIBRARY_PATH"
echo "LD_LIBRARY_PATH set to: $LD_LIBRARY_PATH" # Optional: for debugging

"$IMG2SIMG_PATH" "$SYSTEM_IMG_PATH" "firmware_images/system.sparse.img"
if [ $? -ne 0 ]; then
  echo "Error: img2simg conversion failed."
  exit 1
fi
echo "system.img converted to system.sparse.img."

echo "Deleting non-sparse system.img..."
sudo rm -f "$SYSTEM_IMG_PATH"
echo "Non-sparse system.img deleted."

echo "Renaming system.sparse.img to system.img..."
sudo mv "firmware_images/system.sparse.img" "$SYSTEM_IMG_PATH"
echo "system.sparse.img renamed to system.img."
echo ""

# --- Step: Convert system.img to system.new.dat.br, system.transfer.list ---
log_step 17 "Converting system.img to system.new.dat.br, system.transfer.list" # Renamed from 17
echo "Cloning img2sdat tools..."
git clone https://github.com/IsHacker003/img2sdat.git --depth=1 img2sdat_tools
if [ ! -d "img2sdat_tools" ]; then echo "Failed to clone img2sdat tools."; exit 1; fi

mkdir -p test
echo "Converting firmware_images/system.img to system.new.dat, system.patch.dat and system.transfer.list..."
python3 img2sdat_tools/img2sdat.py "firmware_images/system.img" -o test -v 4 # Use the new, modified system.img here
if [ $? -ne 0 ]; then echo "img2sdat.py failed."; exit 1; fi

echo "Compressing system.new.dat to system.new.dat.br..."
brotli -q 11 test/system.new.dat -o test/system.new.dat.br
if [ $? -ne 0 ]; then echo "Brotli compression failed."; exit 1; fi
rm test/system.new.dat

echo "Generated system.new.dat.br and system.transfer.list."
echo ""

# --- Step: Download OOS vendor files from private repo and add them to the final package ---
log_step 17.1 "Downloading oos-vendor.zip from oos-vendor releases and copying vendor files"
VENDOR_REPO="${GITHUB_REPOSITORY_OWNER}/oos-vendor"
gh release download --repo "$VENDOR_REPO" --pattern "oos-vendor.zip" --clobber
if [ ! -f "oos-vendor.zip" ]; then echo "Error: oos-vendor.zip download failed."; exit 1; fi
mkdir -p vendor_extract
unzip -o oos-vendor.zip -d vendor_extract
cp -r vendor_extract/* test/
echo "Vendor files copied to test/."
echo ""

# --- Step: Replace boot.img with the latest one from the public kernel-to-boot repo ---
log_step 17.2 "Replacing boot.img with latest release from almostdead3/kernel-to-boot"
echo "Deleting old boot.img (from oos-vendor.zip)..."
rm -f test/boot.img

echo "Downloading latest boot.img.zip..."
gh release download --repo almostdead3/kernel-to-boot --pattern "boot.img.zip" --clobber
if [ ! -f "boot.img.zip" ]; then echo "Error: boot.img.zip download failed."; exit 1; fi

mkdir -p boot_extract
unzip -o boot.img.zip -d boot_extract
NEW_BOOT_IMG=$(find boot_extract -type f -name "boot.img" | head -n 1)
if [ -z "$NEW_BOOT_IMG" ]; then echo "Error: boot.img not found inside boot.img.zip."; exit 1; fi

cp "$NEW_BOOT_IMG" test/boot.img
rm -rf boot_extract boot.img.zip
echo "boot.img replaced with the latest release."
echo ""

# --- Step: Zip Final Files for Release ---
log_step 18 "Zipping Final Files for Release" # Renamed from 18
BUILD_DATE=$(date +%Y%m%d)
ROM_FILENAME="OnePlus-Port-ROM-$BUILD_DATE.zip"
RESERVE_IMG_PATH="${ROM_ROOT}/reserve.img"
ROM_ZIP_PATH="test/$ROM_FILENAME"

# MODIFICATION: Move reserve.img into the 'test' directory for zipping
echo "Moving "$RESERVE_IMG_PATH" to test/ for zipping..."
mv "$RESERVE_IMG_PATH" test/
if [ $? -ne 0 ]; then echo "Failed to move reserve.img to test/. Zipping might fail."; exit 1; fi

echo "Zipping final files into "$ROM_ZIP_PATH"..."
# MODIFICATION: Change directory to 'test' and then zip contents
(
  cd test
    zip -r "$ROM_FILENAME" system.new.dat.br system.patch.dat system.transfer.list reserve.img boot.img vendor.new.dat.br vendor.patch.dat vendor.transfer.list META-INF
  if [ $? -ne 0 ]; then echo "Zipping failed."; exit 1; fi
)

echo "ROM_ZIP_PATH="$ROM_ZIP_PATH"" >> "$GITHUB_ENV" # For GitHub Actions to pick up
echo "ROM_FILENAME="$ROM_FILENAME"" >> "$GITHUB_ENV" # For GitHub Actions to pick up
echo ""$ROM_ZIP_PATH" created."
echo ""

# --- Step: Prepare Release Tag Name (for manual trigger) ---
log_step 19 "Preparing Release Tag Name" # Renamed from 19
ROM_BASE_NAME=$(basename "${ROM_FILENAME}" .zip)
RELEASE_TAG="release-${ROM_BASE_NAME}-$(date +%Y%m%d%H%M%S)-${GITHUB_RUN_NUMBER}"
echo "Generated tag for manual release: "$RELEASE_TAG"..."
echo "release_tag=$RELEASE_TAG" >> "$GITHUB_OUTPUT" # For GitHub Actions to pick up
echo "RELEASE_TAG=$RELEASE_TAG" >> "$GITHUB_ENV" # For GitHub Actions to pick up
echo ""

# --- Final Cleanup ---
log_step 20 "Final Cleanup" # Renamed from 20
echo "Cleaning up workspace..."
# Adjusted cleanup to match new flow and remove new temp dirs
# 'firmware_images/*.img' is handled below for the final system.img which is not deleted
sudo rm -rf firmware_images/original_system_mount_point firmware_images/original_system_ext_mount_point firmware_images/original_product_mount_point system_new_final_mount_point system_mount_point services_decompiled OPSystemUI_decompiled Settings_decompiled img2sdat_tools *.dat *.br "$RESERVE_NEW_MOUNT_POINT" "$SYSTEM_TEST_MOUNT_POINT" # Clean up the mount points and temporary directories
sudo rm -rf firmware_images/*.img # Cleans up any remaining .img files in firmware_images, this will now only remove the final system.img
echo "Cleanup complete."
echo ""

echo "Android ROM Porting script finished successfully!"
