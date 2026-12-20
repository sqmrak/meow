use super::{product_toml, q, Product, Spec};
use crate::plist::{self, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

const APP: &str = "com.apple.product-type.application";

pub(super) fn find(spec: &Spec) -> Result<Option<(PathBuf, PathBuf)>, String> {
    let dir = &spec.dir;
    let extension = dir.extension().and_then(|ext| ext.to_str());
    if extension == Some("xcworkspace") {
        return Err("select an .xcodeproj inside the workspace".to_string());
    }
    let project = if extension == Some("xcodeproj") {
        dir.clone()
    } else {
        let explicit = spec.target.is_some() || spec.configuration.is_some();
        if !explicit
            && ["Makefile", "makefile", "GNUmakefile"]
                .iter()
                .any(|name| dir.join(name).is_file())
        {
            return Ok(None);
        }
        let mut projects = Vec::new();
        for entry in fs::read_dir(dir).map_err(|e| format!("{}: {}", dir.display(), e))? {
            let path = entry.map_err(|e| e.to_string())?.path();
            if path.extension().is_some_and(|ext| ext == "xcodeproj") && path.is_dir() {
                projects.push(path);
            }
        }
        match projects.len() {
            0 if explicit => return Err(format!("{}: no .xcodeproj", dir.display())),
            0 => return Ok(None),
            1 => projects.remove(0),
            _ => {
                return Err(format!(
                    "{}: several .xcodeproj bundles, select one explicitly",
                    dir.display()
                ))
            }
        }
    };
    if !spec.set.is_empty() {
        return Err("--set is for Theos Makefiles".to_string());
    }
    let root = project
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    Ok(Some((root.to_path_buf(), project.join("project.pbxproj"))))
}

fn string<'a>(value: &'a Value, key: &str) -> Option<&'a str> {
    value.get(key).and_then(Value::as_str)
}

fn required<'a>(value: &'a Value, key: &str) -> Result<&'a str, String> {
    string(value, key).ok_or_else(|| format!("missing {}", key))
}

fn refs<'a>(value: &'a Value, key: &str) -> Result<Vec<&'a str>, String> {
    let Some(value) = value.get(key) else {
        return Ok(Vec::new());
    };
    let invalid = || format!("invalid {} references", key);
    value
        .as_array()
        .ok_or_else(invalid)?
        .iter()
        .map(|id| id.as_str().ok_or_else(invalid))
        .collect()
}

fn words(text: &str) -> Result<Vec<String>, String> {
    let mut args = Vec::new();
    let mut word = String::new();
    let mut quote = None;
    let mut chars = text.chars();
    while let Some(c) = chars.next() {
        match (quote, c) {
            (Some(q), c) if q == c => quote = None,
            (None, '\'' | '"') => quote = Some(c),
            (None | Some('"'), '\\') => {
                word.push(chars.next().ok_or("unfinished escape in build setting")?)
            }
            (None, c) if c.is_whitespace() => {
                if !word.is_empty() {
                    args.push(std::mem::take(&mut word));
                }
            }
            _ => word.push(c),
        }
    }
    if quote.is_some() {
        return Err("unclosed quote in build setting".to_string());
    }
    if !word.is_empty() {
        args.push(word);
    }
    Ok(args)
}

fn is_source(path: &Path) -> bool {
    matches!(
        path.extension().and_then(|ext| ext.to_str()),
        Some("c" | "m" | "mm" | "cc" | "cpp" | "cxx" | "C" | "s" | "S" | "swift")
    )
}

struct Project<'a> {
    root: &'a Path,
    objects: BTreeMap<&'a str, &'a Value>,
    parents: BTreeMap<&'a str, &'a str>,
    notes: BTreeSet<String>,
}

impl<'a> Project<'a> {
    fn object(&self, id: &str) -> Result<&'a Value, String> {
        self.objects
            .get(id)
            .copied()
            .ok_or_else(|| format!("missing Xcode object {}", id))
    }

    fn note(&mut self, message: impl Into<String>) {
        self.notes.insert(message.into());
    }

    fn configuration(
        &self,
        owner: &Value,
        name: Option<&str>,
    ) -> Result<(&'a str, &'a Value), String> {
        let list = self.object(required(owner, "buildConfigurationList")?)?;
        let name = name
            .or_else(|| string(list, "defaultConfigurationName"))
            .unwrap_or("Release");
        for id in refs(list, "buildConfigurations")? {
            let cfg = self.object(id)?;
            if string(cfg, "name") == Some(name) {
                return Ok((required(cfg, "name")?, cfg));
            }
        }
        Err(format!("Xcode configuration {:?} was not found", name))
    }

    fn path(&self, id: &str, depth: usize) -> Result<PathBuf, String> {
        if depth == 128 {
            return Err(format!("too many Xcode groups above {}", id));
        }
        let node = self.object(id)?;
        let part = string(node, "path").unwrap_or("");
        let mut path = match string(node, "sourceTree").unwrap_or("<group>") {
            "<group>" => match self.parents.get(id) {
                Some(parent) => self.path(parent, depth + 1)?,
                None => PathBuf::new(),
            },
            "SOURCE_ROOT" => PathBuf::new(),
            tree => return Err(format!("unsupported sourceTree {}", tree)),
        };
        if Path::new(part).is_absolute() || part.contains(['$', '\\']) || part.starts_with('-') {
            return Err(format!("unsupported Xcode path {:?}", part));
        }
        path.push(part);
        Ok(path)
    }

    fn local_path(&self, path: &Path) -> Result<String, String> {
        // Joining PBX groups introduces native separators on Windows.
        let text = path.to_string_lossy();
        if path.is_absolute() || text.contains('$') || (!cfg!(windows) && text.contains('\\')) {
            return Err(format!("unsupported project path {}", path.display()));
        }
        let resolved = self
            .root
            .join(path)
            .canonicalize()
            .map_err(|e| format!("{}: {}", path.display(), e))?;
        let relative = resolved
            .strip_prefix(self.root)
            .map_err(|_| format!("{} is outside the project directory", path.display()))?;
        // keep the project spelling for a file or folder linked inside the project
        use std::path::Component;
        let local = if path
            .components()
            .all(|part| matches!(part, Component::Normal(_) | Component::CurDir))
        {
            path
        } else {
            relative
        };
        let mut parts = Vec::new();
        for part in local.components() {
            if let Component::Normal(p) = part {
                parts.push(
                    p.to_str()
                        .ok_or_else(|| format!("invalid UTF-8 path {}", path.display()))?,
                );
            }
        }
        Ok(parts.join("/"))
    }

    fn file_path(&self, id: &str) -> Result<String, String> {
        let node = self.object(id)?;
        required(node, "path")?;
        self.local_path(&self.path(id, 0)?)
    }

    fn synchronized_files(&mut self, group: &str, target: &str) -> Result<BTreeSet<String>, String> {
        let node = self.object(group)?;
        if required(node, "isa")? != "PBXFileSystemSynchronizedRootGroup" {
            return Err(format!("invalid synchronized group {}", group));
        }
        let base = PathBuf::from(self.file_path(group)?);
        let mut excluded = BTreeSet::new();
        for id in refs(node, "exceptions")? {
            let exception = self.object(id)?;
            if string(exception, "target") == Some(target) {
                for name in refs(exception, "membershipExceptions")? {
                    excluded.insert(base.join(name));
                }
            }
        }
        let mut found = BTreeSet::new();
        let mut pending = vec![base];
        while let Some(dir) = pending.pop() {
            let entries = fs::read_dir(self.root.join(&dir))
                .map_err(|e| format!("{}: {}", dir.display(), e))?;
            for entry in entries {
                let entry = entry.map_err(|e| e.to_string())?;
                let path = dir.join(entry.file_name());
                if entry.file_name().to_string_lossy().starts_with('.') || excluded.contains(&path) {
                    continue;
                }
                let kind = entry.file_type().map_err(|e| format!("{}: {}", path.display(), e))?;
                if kind.is_symlink() {
                    self.note(format!("linked path {} needs review", path.display()));
                    continue;
                }
                let ext = path.extension().and_then(|s| s.to_str()).unwrap_or("");
                if kind.is_dir() {
                    match ext {
                        "xcassets" | "xcdatamodeld" | "bundle" | "framework" | "xcodeproj" => {
                            self.note(format!("{} needs manual packaging or compilation", path.display()));
                        }
                        _ => pending.push(path),
                    }
                } else if kind.is_file() {
                    found.insert(self.local_path(&path)?);
                }
            }
        }
        Ok(found)
    }

    fn resource(
        &mut self,
        id: &str,
        localized: bool,
        files: &mut Vec<(String, String)>,
        trees: &mut Vec<(String, String)>,
    ) -> Result<(), String> {
        let node = self.object(id)?;
        if string(node, "isa") == Some("PBXVariantGroup") && !localized {
            for child in refs(node, "children")? {
                self.resource(child, true, files, trees)?;
            }
            return Ok(());
        }
        let path = self.file_path(id)?;
        let folder = string(node, "lastKnownFileType").or_else(|| string(node, "explicitFileType"))
            == Some("folder");
        self.resource_path(path, localized, folder, files, trees)
    }

    fn resource_path(
        &mut self,
        path: String,
        localized: bool,
        folder: bool,
        files: &mut Vec<(String, String)>,
        trees: &mut Vec<(String, String)>,
    ) -> Result<(), String> {
        let input = Path::new(&path);
        let name = input
            .file_name()
            .and_then(|n| n.to_str())
            .ok_or("resource has no filename")?;
        match input.extension().and_then(|ext| ext.to_str()) {
            Some(
                "xcassets" | "storyboard" | "xib" | "xcdatamodel" | "xcdatamodeld"
                | "xcmappingmodel" | "mlmodel" | "metal" | "intentdefinition" | "xcstrings"
                | "atlas" | "scnassets",
            ) => {
                self.note(format!("{} needs an Xcode resource compiler", path));
                return Ok(());
            }
            _ => (),
        }
        let destination = if localized {
            let region = input
                .parent()
                .and_then(Path::file_name)
                .and_then(|name| name.to_str())
                .filter(|name| name.ends_with(".lproj"))
                .ok_or_else(|| format!("{} has no .lproj directory", path))?;
            format!("{}/{}", region, name)
        } else {
            name.to_string()
        };
        if self.root.join(input).is_dir() {
            if !folder {
                self.note(format!(
                    "{} has an unsupported resource directory type",
                    path
                ));
                return Ok(());
            }
            trees.push((path, destination));
        } else {
            files.push((path, destination));
        }
        Ok(())
    }

    fn link(&mut self, id: &str, build: &Value, output: &mut Product) -> Result<(), String> {
        let node = self.object(id)?;
        let input = Path::new(required(node, "path")?);
        let name = input
            .file_stem()
            .and_then(|name| name.to_str())
            .ok_or("link input has no name")?;
        let weak = build
            .get("settings")
            .and_then(|s| s.get("ATTRIBUTES"))
            .and_then(Value::as_array)
            .is_some_and(|attrs| attrs.iter().any(|attr| attr.as_str() == Some("Weak")));
        if string(node, "sourceTree") == Some("SDKROOT") {
            match input.extension().and_then(|ext| ext.to_str()) {
                Some("framework")
                    if input.starts_with("System/Library/Frameworks")
                        || input.starts_with("System/Library/PrivateFrameworks") =>
                {
                    if input.starts_with("System/Library/PrivateFrameworks") {
                        let flag = "-F${SDK}/System/Library/PrivateFrameworks".to_string();
                        if !output.ldflags.contains(&flag) {
                            output.cflags.push(flag.clone());
                            output.ldflags.push(flag);
                        }
                    }
                    if weak {
                        output
                            .ldflags
                            .extend(["-weak_framework".to_string(), name.to_string()]);
                    } else {
                        output.frameworks.push(name.to_string());
                    }
                    return Ok(());
                }
                Some("tbd" | "dylib")
                    if input.starts_with("usr/lib") && name.starts_with("lib") =>
                {
                    let lib = &name[3..];
                    if weak {
                        output.ldflags.push(format!("-weak-l{}", lib));
                    } else {
                        output.libs.push(lib.to_string());
                    }
                    return Ok(());
                }
                _ => return Err(format!("unsupported SDK link input {}", input.display())),
            }
        }
        let path = self.file_path(id)?;
        if input.extension().is_some_and(|ext| ext == "a") && !weak {
            output.ldflags.push(format!("./{}", path));
            return Ok(());
        }
        Err(format!("unsupported link input {}", path))
    }
}

fn settings(
    project: &mut Project<'_>,
    configs: &[&Value],
) -> Result<BTreeMap<String, String>, String> {
    let mut result = BTreeMap::<String, String>::new();
    for config in configs {
        for key in [
            "baseConfigurationReference",
            "baseConfigurationReferenceAnchor",
        ] {
            if config.get(key).is_some() {
                project.note("xcconfig settings need to be copied by hand");
            }
        }
        let Some(Value::Dict(entries)) = config.get("buildSettings") else {
            continue;
        };
        for (key, value) in entries {
            if key.contains('[') {
                project.note(format!("conditional build setting {} needs review", key));
                continue;
            }
            let value = match value {
                Value::String(value) => value.clone(),
                Value::Array(values) => values
                    .iter()
                    .map(|word| {
                        let word = word
                            .as_str()
                            .ok_or_else(|| format!("invalid list in {}", key))?;
                        Ok(q(word))
                    })
                    .collect::<Result<Vec<_>, String>>()?
                    .join(" "),
                _ => return Err(format!("invalid build setting {}", key)),
            };
            let inherited = result.get(key).map(String::as_str).unwrap_or("");
            // xcode can put inherited inside a list as a single quoted item
            let value = value
                .replace("\"$(inherited)\"", inherited)
                .replace("\"${inherited}\"", inherited)
                .replace("$(inherited)", inherited)
                .replace("${inherited}", inherited);
            result.insert(key.clone(), value);
        }
    }
    Ok(result)
}

fn resolve(
    text: &str,
    settings: &BTreeMap<String, String>,
    depth: usize,
) -> Result<String, String> {
    if depth == 16 {
        return Err("Xcode build variables nest too deeply".to_string());
    }
    plist::substitute_vars(text, |key| resolve_key(key, settings, depth))
}

fn resolve_key(
    key: &str,
    settings: &BTreeMap<String, String>,
    depth: usize,
) -> Result<String, String> {
    let (key, modifier) = key
        .split_once(':')
        .map_or((key, None), |(key, modifier)| (key, Some(modifier)));
    let value = resolve(
        settings
            .get(key)
            .ok_or_else(|| format!("unknown Xcode build variable {}", key))?,
        settings,
        depth + 1,
    )?;
    match modifier {
        None => Ok(value),
        Some("rfc1034identifier") => Ok(value
            .chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || c == '.' || c == '-' {
                    c
                } else {
                    '-'
                }
            })
            .collect()),
        Some(other) => Err(format!(
            "unsupported Xcode build variable modifier {}",
            other
        )),
    }
}

fn value(settings: &BTreeMap<String, String>, key: &str) -> Result<Option<String>, String> {
    settings
        .get(key)
        .map(|text| resolve(text, settings, 0).map_err(|e| format!("{}: {}", key, e)))
        .transpose()
}

pub(super) fn convert(
    spec: &Spec,
    root: &Path,
    file: &Path,
) -> Result<(String, Vec<String>), String> {
    let root = root
        .canonicalize()
        .map_err(|e| format!("{}: {}", root.display(), e))?;
    let bytes = fs::read(file).map_err(|e| format!("{}: {}", file.display(), e))?;
    let value = plist::parse(&bytes).map_err(|e| format!("{}: {}", file.display(), e))?;
    convert_project(spec, &root, &value).map_err(|e| format!("{}: {}", file.display(), e))
}

fn convert_project(
    spec: &Spec,
    root: &Path,
    graph: &Value,
) -> Result<(String, Vec<String>), String> {
    let Some(Value::Dict(objects)) = graph.get("objects") else {
        return Err("missing Xcode objects".to_string());
    };
    let mut project = Project {
        root,
        objects: BTreeMap::new(),
        parents: BTreeMap::new(),
        notes: BTreeSet::new(),
    };
    for (id, object) in objects {
        if project.objects.insert(id.as_str(), object).is_some() {
            return Err(format!("duplicate Xcode object {}", id));
        }
    }
    for (id, object) in &project.objects {
        if !matches!(
            string(object, "isa"),
            Some("PBXGroup" | "PBXVariantGroup" | "XCVersionGroup")
        ) {
            continue;
        }
        for child in refs(object, "children")? {
            if project
                .parents
                .insert(child, id)
                .is_some_and(|parent| parent != *id)
            {
                return Err(format!("Xcode object {} belongs to several groups", child));
            }
        }
    }
    let top = project.object(required(graph, "rootObject")?)?;
    let mut targets = Vec::new();
    for id in refs(top, "targets")? {
        let target = project.object(id)?;
        let name = required(target, "name")?;
        if spec.target.as_deref().is_some_and(|chosen| chosen != name) {
            continue;
        }
        if string(target, "productType") == Some(APP) {
            targets.push((id, name, target));
        }
    }
    let (target_id, target_name, target) = match targets.as_slice() {
        [(id, name, target)] => (*id, *name, *target),
        [] => {
            return Err(match &spec.target {
                Some(name) => format!("no iOS app target named {:?}", name),
                None => "no iOS app target".to_string(),
            })
        }
        _ => {
            return Err(format!(
                "select an iOS app with --target: {}",
                targets
                    .iter()
                    .map(|(_, name, _)| *name)
                    .collect::<Vec<_>>()
                    .join(", ")
            ))
        }
    };

    let (configuration, target_config) =
        project.configuration(target, spec.configuration.as_deref())?;
    let (_, project_config) = project.configuration(top, Some(configuration))?;
    let mut settings = settings(&mut project, &[project_config, target_config])?;
    for (key, value) in [
        ("TARGET_NAME", target_name),
        ("CONFIGURATION", configuration),
        ("SRCROOT", "."),
        ("SOURCE_ROOT", "."),
        ("PROJECT_DIR", "."),
        ("PLATFORM_NAME", "iphoneos"),
    ] {
        settings.insert(key.to_string(), value.to_string());
    }
    settings
        .entry("PRODUCT_NAME".to_string())
        .or_insert_with(|| target_name.to_string());
    let product = resolve(&settings["PRODUCT_NAME"], &settings, 0)?;
    // Keep PRODUCT_NAME for the display name and bundle identifier in Info.plist.
    let name: String = product
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || "._-".contains(*c))
        .collect();
    if product.contains(['/', '\\']) || !crate::kinds::valid_name(&name) {
        return Err(format!(
            "Xcode product name {:?} cannot be used as a meow product name",
            product
        ));
    }
    if name != product {
        project.note(format!(
            "using {:?} as the executable for {:?}",
            name, product
        ));
    }
    settings.insert("EXECUTABLE_NAME".to_string(), name.clone());
    settings.insert("WRAPPER_NAME".to_string(), format!("{}.app", name));
    settings.insert(
        "PRODUCT_MODULE_NAME".to_string(),
        name.replace(['-', '.'], "_"),
    );
    settings
        .entry("DEVELOPMENT_LANGUAGE".to_string())
        .or_insert_with(|| string(top, "developmentRegion").unwrap_or("en").to_string());
    settings
        .entry("PACKAGE_TYPE".to_string())
        .or_insert_with(|| "APPL".to_string());

    let sdk = value(&settings, "SDKROOT")?.unwrap_or_else(|| "iphoneos".to_string());
    let version = sdk
        .strip_prefix("iphoneos")
        .ok_or_else(|| format!("SDKROOT {} is not an iOS device SDK", sdk))?;
    if !version.is_empty() && crate::ios::parse(version).is_none() {
        return Err(format!("invalid iOS SDK version {:?}", version));
    }
    let min_ios = value(&settings, "IPHONEOS_DEPLOYMENT_TARGET")?
        .ok_or("set IPHONEOS_DEPLOYMENT_TARGET in Xcode before migrating")?;
    let min = crate::ios::parse(&min_ios)
        .ok_or_else(|| format!("invalid IPHONEOS_DEPLOYMENT_TARGET {:?}", min_ios))?;
    let standard = if min > (10, 3) {
        "arm64"
    } else {
        "armv7 arm64"
    };
    for (key, value) in [
        ("ARCHS_STANDARD", standard),
        ("ARCHS_STANDARD_32_64_BIT", "armv7 arm64"),
        ("ARCHS_STANDARD_32_BIT", "armv7"),
        ("ARCHS_STANDARD_64_BIT", "arm64"),
        ("ARCHS_UNIVERSAL_IPHONE_OS", "armv7 arm64"),
    ] {
        settings.insert(key.to_string(), value.to_string());
    }
    let mut archs = words(&value(&settings, "ARCHS")?.unwrap_or_else(|| standard.to_string()))?;
    if let Some(valid) = value(&settings, "VALID_ARCHS")? {
        let valid = words(&valid)?;
        archs.retain(|arch| valid.contains(arch));
    }
    if let Some(excluded) = value(&settings, "EXCLUDED_ARCHS")? {
        let excluded = words(&excluded)?;
        archs.retain(|arch| !excluded.contains(arch));
    }
    if archs.is_empty() {
        return Err("Xcode settings select no device architectures".to_string());
    }
    for arch in &archs {
        crate::ios::check_min(arch, min)?;
    }
    let info = value(&settings, "INFOPLIST_FILE")?
        .ok_or("Xcode target needs an explicit INFOPLIST_FILE")?;
    let info = project.local_path(Path::new(&info))?;
    let info_bytes = fs::read(root.join(&info)).map_err(|e| format!("{}: {}", info, e))?;
    let mut info_value = plist::parse(&info_bytes).map_err(|e| format!("{}: {}", info, e))?;
    if !matches!(info_value, Value::Dict(_)) {
        return Err(format!("{}: Info.plist must be a dictionary", info));
    }
    let mut vars = BTreeMap::new();
    plist::map_strings(&mut info_value, &mut |text| {
        plist::substitute_vars(text, |key| {
            let expanded = resolve_key(key, &settings, 0)?;
            vars.insert(key.to_string(), expanded.clone());
            Ok(expanded)
        })
    })
    .map_err(|e| format!("{}: {}", info, e))?;
    if let Some(executable) = string(&info_value, "CFBundleExecutable") {
        if executable != name {
            return Err(format!(
                "{}: CFBundleExecutable {:?} differs from product {:?}",
                info, executable, name
            ));
        }
    }
    if settings
        .get("GENERATE_INFOPLIST_FILE")
        .is_some_and(|value| value == "YES")
        || settings.keys().any(|key| key.starts_with("INFOPLIST_KEY_"))
    {
        project.note("copy generated Info.plist entries, including INFOPLIST_KEY_* settings, into the source plist");
    }
    if info_value.get("CFBundleExecutable").is_none()
        || info_value.get("CFBundleIdentifier").is_none()
    {
        project.note(format!(
            "{} needs CFBundleExecutable and CFBundleIdentifier",
            info
        ));
    }

    let mut output = Product {
        name,
        kind: "app",
        archs: Some(archs),
        arc: Some(value(&settings, "CLANG_ENABLE_OBJC_ARC")?.as_deref() == Some("YES")),
        bridging_header: value(&settings, "SWIFT_OBJC_BRIDGING_HEADER")?
            .filter(|path| !path.is_empty())
            .map(|path| project.local_path(Path::new(&path)))
            .transpose()?,
        entitlements: value(&settings, "CODE_SIGN_ENTITLEMENTS")?
            .filter(|path| !path.is_empty())
            .map(|path| project.local_path(Path::new(&path)))
            .transpose()?,
        info_plist: Some(info),
        ..Default::default()
    };
    for (key, prefix) in [
        ("HEADER_SEARCH_PATHS", "-I"),
        ("USER_HEADER_SEARCH_PATHS", "-iquote"),
        ("SYSTEM_HEADER_SEARCH_PATHS", "-isystem"),
        ("FRAMEWORK_SEARCH_PATHS", "-F"),
        ("LIBRARY_SEARCH_PATHS", "-L"),
        ("GCC_PREPROCESSOR_DEFINITIONS", "-D"),
        ("OTHER_CFLAGS", ""),
        ("OTHER_CPLUSPLUSFLAGS", ""),
        ("OTHER_LDFLAGS", ""),
        ("OTHER_SWIFT_FLAGS", ""),
        ("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "-D"),
    ] {
        let Some(text) = value(&settings, key)? else {
            continue;
        };
        let args = words(&text)?;
        for arg in args {
            if arg.contains("**") && key.ends_with("SEARCH_PATHS") {
                project.note(format!(
                    "recursive search path {} in {} needs review",
                    arg, key
                ));
                continue;
            }
            if key == "OTHER_CPLUSPLUSFLAGS" {
                project.note("OTHER_CPLUSPLUSFLAGS needs per-language compiler flags");
                break;
            }
            let flag = format!("{}{}", prefix, arg);
            match key {
                "OTHER_LDFLAGS" | "LIBRARY_SEARCH_PATHS" => output.ldflags.push(flag),
                "FRAMEWORK_SEARCH_PATHS" => {
                    output.cflags.push(flag.clone());
                    output.ldflags.push(flag);
                }
                "OTHER_SWIFT_FLAGS" | "SWIFT_ACTIVE_COMPILATION_CONDITIONS" => {
                    output.swiftflags.push(flag)
                }
                _ => output.cflags.push(flag),
            }
        }
    }
    if let Some(prefix) = value(&settings, "GCC_PREFIX_HEADER")?.filter(|path| !path.is_empty()) {
        output.cflags.extend([
            "-include".to_string(),
            project.local_path(Path::new(&prefix))?,
        ]);
    }
    if let Some(version) = value(&settings, "SWIFT_VERSION")? {
        output.swiftflags.extend([
            "-swift-version".to_string(),
            version.trim_end_matches(".0").to_string(),
        ]);
    }

    for key in [
        "dependencies",
        "packageProductDependencies",
        "buildRules",
    ] {
        if !refs(target, key)?.is_empty() {
            project.note(format!("Xcode target {} needs to be migrated by hand", key));
        }
    }
    let mut files = Vec::new();
    let mut trees = Vec::new();
    for id in refs(target, "buildPhases")? {
        let phase = project.object(id)?;
        let phase_kind = required(phase, "isa")?;
        if !matches!(
            phase_kind,
            "PBXSourcesBuildPhase" | "PBXResourcesBuildPhase" | "PBXFrameworksBuildPhase"
        ) {
            project.note(format!(
                "{} phase needs to be migrated by hand",
                string(phase, "name").unwrap_or(phase_kind)
            ));
            continue;
        }
        for id in refs(phase, "files")? {
            let build = project.object(id)?;
            let Some(reference) = string(build, "fileRef") else {
                project.note(format!(
                    "{} contains a build file without a file reference",
                    phase_kind
                ));
                continue;
            };
            let result = match phase_kind {
                "PBXSourcesBuildPhase" => project.file_path(reference).and_then(|path| {
                    let source = Path::new(&path);
                    if !root.join(source).is_file() {
                        return Err(format!("{} is not a source file", path));
                    }
                    if !is_source(source) || path.contains(['*', '?', '[']) {
                        return Err(format!("unsupported source {}", path));
                    }
                    if let Some(flags) = build
                        .get("settings")
                        .and_then(|s| string(s, "COMPILER_FLAGS"))
                    {
                        project.note(format!(
                            "per-file compiler flags for {} need review: {}",
                            path, flags
                        ));
                    }
                    if string(build, "platformFilter").is_some()
                        || !refs(build, "platformFilters")?.is_empty()
                    {
                        project.note(format!("platform filter on {} needs review", path));
                    }
                    output.src.push(path);
                    Ok(())
                }),
                "PBXResourcesBuildPhase" => {
                    project.resource(reference, false, &mut files, &mut trees)
                }
                _ => project.link(reference, build, &mut output),
            };
            if let Err(e) = result {
                project.note(format!("{}: {}", phase_kind, e));
            }
        }
    }
    let mut seen: BTreeSet<_> = output.src.iter().cloned()
        .chain(files.iter().map(|(from, _)| from.clone())).collect();
    for group in refs(target, "fileSystemSynchronizedGroups")? {
        for path in project.synchronized_files(group, target_id)? {
            if output.info_plist.as_ref() == Some(&path) || !seen.insert(path.clone()) {
                continue;
            }
            let input = Path::new(&path);
            if is_source(input) {
                if path.contains(['*', '?', '[']) {
                    return Err(format!("unsupported source {}", path));
                }
                output.src.push(path);
                continue;
            }
            match input.extension().and_then(|ext| ext.to_str()) {
                Some("h" | "hpp" | "hh" | "pch" | "entitlements" | "xcconfig" | "modulemap") => (),
                Some("png" | "jpg" | "jpeg" | "gif" | "pdf" | "strings" | "stringsdict"
                    | "plist" | "json" | "ttf" | "otf" | "wav" | "mp3" | "html" | "css" | "js") => {
                    let localized = input.parent().and_then(Path::extension).is_some_and(|s| s == "lproj");
                    project.resource_path(path, localized, false, &mut files, &mut trees)?;
                }
                _ => project.note(format!("{} needs review", path)),
            }
        }
    }
    if output.src.is_empty() {
        return Err(format!(
            "target {} has no supported source files",
            target_name
        ));
    }
    if targets.len() != refs(top, "targets")?.len() {
        project.note(format!("only target {:?} was migrated", target_name));
    }
    let mut out = String::from("# made by `meow migrate` from an xcode project\n[project]\n");
    out.push_str(&format!(
        "name = {}\nmin_ios = {}\n",
        q(&output.name),
        q(&min_ios)
    ));
    if !version.is_empty() {
        out.push_str(&format!("sdk = {}\n", q(version)));
    }
    product_toml(&output, true, &mut out);
    if !vars.is_empty() {
        let entries = vars
            .iter()
            .map(|(k, v)| format!("{} = {}", q(k), q(v)))
            .collect::<Vec<_>>()
            .join(", ");
        out.push_str(&format!("plist_vars = {{ {} }}\n", entries));
    }
    for (key, pairs) in [("resource_file", files), ("resource_tree", trees)] {
        for (from, to) in pairs {
            out.push_str(&format!(
                "\n[[project.{}]]\nfrom = {}\nto = {}\n",
                key,
                q(&from),
                q(&to)
            ));
        }
    }
    Ok((out, project.notes.into_iter().collect()))
}
