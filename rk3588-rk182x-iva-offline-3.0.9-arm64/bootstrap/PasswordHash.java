import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.nio.charset.StandardCharsets;
import org.jeecg.common.util.PasswordUtil;

public final class PasswordHash {
    public static void main(String[] args) throws Exception {
        BufferedReader input = new BufferedReader(
            new InputStreamReader(System.in, StandardCharsets.UTF_8)
        );
        String username = input.readLine();
        String password = input.readLine();
        String salt = input.readLine();
        if (username == null || password == null || salt == null || salt.length() != 8) {
            throw new IllegalArgumentException("username, password and 8-byte salt required");
        }
        System.out.println(PasswordUtil.encrypt(username, password, salt));
    }
}
