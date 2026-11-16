use anyhow::{Result, bail};
use zeroize::Zeroizing;

const SERVICE: &str = "app.doppiko.desktop";
const ACCOUNT: &str = "openai-api-key";

pub fn configured() -> bool {
    #[cfg(target_os = "macos")]
    {
        use security_framework::item::{ItemClass, ItemSearchOptions, Limit};
        match ItemSearchOptions::new()
            .class(ItemClass::generic_password())
            .service(SERVICE)
            .account(ACCOUNT)
            .load_attributes(true)
            .limit(Limit::Max(1))
            .search()
        {
            Ok(items) => !items.is_empty(),
            Err(error) => error.code() == -25308,
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

pub fn read() -> Result<Zeroizing<String>> {
    #[cfg(target_os = "macos")]
    {
        let bytes = Zeroizing::new(
            security_framework::passwords::get_generic_password(SERVICE, ACCOUNT)
                .map_err(|_| anyhow::anyhow!("Добавьте OpenAI API key в настройках Doppiko"))?,
        );
        Ok(Zeroizing::new(std::str::from_utf8(&bytes)?.to_owned()))
    }
    #[cfg(not(target_os = "macos"))]
    {
        bail!("System Keychain is only available on macOS")
    }
}

pub fn save(value: &str) -> Result<()> {
    let value = value.trim();
    if !value.starts_with("sk-") || value.len() <= 20 || value.chars().any(char::is_whitespace) {
        bail!("Проверьте формат API key");
    }
    #[cfg(target_os = "macos")]
    {
        security_framework::passwords::set_generic_password(SERVICE, ACCOUNT, value.as_bytes())?;
    }
    Ok(())
}

pub fn delete() -> Result<()> {
    #[cfg(target_os = "macos")]
    {
        security_framework::passwords::delete_generic_password(SERVICE, ACCOUNT)?;
    }
    Ok(())
}
