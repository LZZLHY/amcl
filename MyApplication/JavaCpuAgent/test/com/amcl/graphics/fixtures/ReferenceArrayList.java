package it.unimi.dsi.fastutil.objects;

/** 仅提供真实子通道方法分配的定长、初值为空的附件列表。 */
public final class ReferenceArrayList extends java.util.ArrayList<Object> {
    public void size(int count) {
        if (!isEmpty() || count < 0 || count > 1) throw new AssertionError("attachment list");
        while (size() < count) add(null);
    }
}
