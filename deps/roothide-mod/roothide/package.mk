# roothide package scheme module for mainline theos.
# Ported from theos' bundled rootless module (vendor/mod/rootless) — mainline
# theos ships no roothide scheme, so this repo provides one. Loaded when
# THEOS_PACKAGE_SCHEME=roothide and THEOS_MODULE_PATH=<repo>/mod are passed.
# Roothide jbrooot is a randomized/relocated root, so the deb must NOT bake in
# a /var/jb prefix (that is rootless only). Files are packaged relative to the
# jbrooot root and resolved at load via @loader_path/.jbroot.
THEOS_PACKAGE_INSTALL_PREFIX =
