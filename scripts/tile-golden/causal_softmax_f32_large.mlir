cuda_tile.module @m {
  entry @causal_softmax_f32_large(%arg0: tile<ptr<f32>>, %arg1: tile<i32>, %arg2: tile<ptr<f32>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = constant <i32: 4> : tile<i32>
    %3 = constant <i32: 1> : tile<i32>
    %4 = constant <f32: -Infinity> : tile<f32>
    %5 = constant <f32: 0.0> : tile<f32>
    %6, %7 = for %8 in (%1 to %2, step %3) : tile<i32> iter_values(%9 = %4, %10 = %5) -> (tile<f32>, tile<f32>) {
      %11 = assume div_by<16>, %arg0 : tile<ptr<f32>>
      %12 = make_tensor_view %11, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xf32, strides=[4096, 1]>
      %13 = make_partition_view %12 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>
      %14, %15, %16 = get_tile_block_id : tile<i32>
      %17, %18 = load_view_tko weak %13[%14, %8] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
      %19 = constant <i32: 1024> : tile<i32>
      %20 = muli %8, %19 : tile<i32>
      %21 = reshape %20 : tile<i32> -> tile<1x1xi32>
      %22 = broadcast %21 : tile<1x1xi32> -> tile<1x1024xi32>
      %23 = iota : tile<1xi32>
      %24 = reshape %23 : tile<1xi32> -> tile<1x1xi32>
      %25 = broadcast %24 : tile<1x1xi32> -> tile<1x1024xi32>
      %26 = constant <i32: 0> : tile<1x1024xi32>
      %27 = muli %25, %26 : tile<1x1024xi32>
      %28 = addi %22, %27 : tile<1x1024xi32>
      %29 = iota : tile<1024xi32>
      %30 = reshape %29 : tile<1024xi32> -> tile<1x1024xi32>
      %31 = addi %28, %30 : tile<1x1024xi32>
      %32, %33, %34 = get_tile_block_id : tile<i32>
      %35 = addi %32, %arg1 : tile<i32>
      %36 = reshape %35 : tile<i32> -> tile<1x1xi32>
      %37 = broadcast %36 : tile<1x1xi32> -> tile<1x1024xi32>
      %38 = cmpi less_than_or_equal %31, %37, signed : tile<1x1024xi32> -> tile<1x1024xi1>
      %39 = constant <f32: -Infinity> : tile<1x1024xf32>
      %40 = select %38, %17, %39 : tile<1x1024xi1>, tile<1x1024xf32>
      %41 = reshape %40 : tile<1x1024xf32> -> tile<1024xf32>
      %42 = reduce %41 dim=0 identities=[-Infinity : f32] : tile<1024xf32> -> tile<f32> (%43: tile<f32>, %44: tile<f32>) {
        %45 = maxf %43, %44 : tile<f32>
        yield %45 : tile<f32>
      }
      %46 = maxf %9, %42 : tile<f32>
      %47 = subf %9, %46 rounding<nearest_even> : tile<f32>
      %48 = exp %47 : tile<f32>
      %49 = reshape %46 : tile<f32> -> tile<1x1xf32>
      %50 = broadcast %49 : tile<1x1xf32> -> tile<1x1024xf32>
      %51 = subf %40, %50 rounding<nearest_even> : tile<1x1024xf32>
      %52 = exp %51 : tile<1x1024xf32>
      %53 = reshape %52 : tile<1x1024xf32> -> tile<1024xf32>
      %54 = reduce %53 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%55: tile<f32>, %56: tile<f32>) {
        %57 = addf %55, %56 rounding<nearest_even> : tile<f32>
        yield %57 : tile<f32>
      }
      %58 = mulf %10, %48 rounding<nearest_even> : tile<f32>
      %59 = addf %58, %54 rounding<nearest_even> : tile<f32>
      continue %46, %59 : tile<f32>, tile<f32>
    }
    %60 = constant <i32: 0> : tile<i32>
    %61 = assume div_by<16>, %arg0 : tile<ptr<f32>>
    %62 = make_tensor_view %61, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xf32, strides=[4096, 1]>
    %63 = make_partition_view %62 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>
    %64, %65, %66 = get_tile_block_id : tile<i32>
    %67, %68 = load_view_tko weak %63[%64, %60] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %69 = constant <i32: 1024> : tile<i32>
    %70 = muli %60, %69 : tile<i32>
    %71 = reshape %70 : tile<i32> -> tile<1x1xi32>
    %72 = broadcast %71 : tile<1x1xi32> -> tile<1x1024xi32>
    %73 = iota : tile<1xi32>
    %74 = reshape %73 : tile<1xi32> -> tile<1x1xi32>
    %75 = broadcast %74 : tile<1x1xi32> -> tile<1x1024xi32>
    %76 = constant <i32: 0> : tile<1x1024xi32>
    %77 = muli %75, %76 : tile<1x1024xi32>
    %78 = addi %72, %77 : tile<1x1024xi32>
    %79 = iota : tile<1024xi32>
    %80 = reshape %79 : tile<1024xi32> -> tile<1x1024xi32>
    %81 = addi %78, %80 : tile<1x1024xi32>
    %82, %83, %84 = get_tile_block_id : tile<i32>
    %85 = addi %82, %arg1 : tile<i32>
    %86 = reshape %85 : tile<i32> -> tile<1x1xi32>
    %87 = broadcast %86 : tile<1x1xi32> -> tile<1x1024xi32>
    %88 = cmpi less_than_or_equal %81, %87, signed : tile<1x1024xi32> -> tile<1x1024xi1>
    %89 = constant <f32: -Infinity> : tile<1x1024xf32>
    %90 = select %88, %67, %89 : tile<1x1024xi1>, tile<1x1024xf32>
    %91 = reshape %6 : tile<f32> -> tile<1x1xf32>
    %92 = broadcast %91 : tile<1x1xf32> -> tile<1x1024xf32>
    %93 = subf %90, %92 rounding<nearest_even> : tile<1x1024xf32>
    %94 = exp %93 : tile<1x1024xf32>
    %95 = reshape %7 : tile<f32> -> tile<1x1xf32>
    %96 = broadcast %95 : tile<1x1xf32> -> tile<1x1024xf32>
    %97 = divf %94, %96 rounding<nearest_even> : tile<1x1024xf32>
    %98 = assume div_by<16>, %arg2 : tile<ptr<f32>>
    %99 = make_tensor_view %98, shape = [4, 4096], strides = [4096, 1] : tensor_view<4x4096xf32, strides=[4096, 1]>
    %100 = make_partition_view %99 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>
    %101, %102, %103 = get_tile_block_id : tile<i32>
    %104 = constant <i32: 4> : tile<i32>
    %105 = muli %102, %104 : tile<i32>
    %106 = store_view_tko weak %97, %100[%64, %105] token=%0 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %107 = constant <i32: 1> : tile<i32>
    %108, %109 = load_view_tko weak %63[%64, %107] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %110 = constant <i32: 1024> : tile<i32>
    %111 = muli %107, %110 : tile<i32>
    %112 = reshape %111 : tile<i32> -> tile<1x1xi32>
    %113 = broadcast %112 : tile<1x1xi32> -> tile<1x1024xi32>
    %114 = iota : tile<1xi32>
    %115 = reshape %114 : tile<1xi32> -> tile<1x1xi32>
    %116 = broadcast %115 : tile<1x1xi32> -> tile<1x1024xi32>
    %117 = constant <i32: 0> : tile<1x1024xi32>
    %118 = muli %116, %117 : tile<1x1024xi32>
    %119 = addi %113, %118 : tile<1x1024xi32>
    %120 = iota : tile<1024xi32>
    %121 = reshape %120 : tile<1024xi32> -> tile<1x1024xi32>
    %122 = addi %119, %121 : tile<1x1024xi32>
    %123, %124, %125 = get_tile_block_id : tile<i32>
    %126 = addi %123, %arg1 : tile<i32>
    %127 = reshape %126 : tile<i32> -> tile<1x1xi32>
    %128 = broadcast %127 : tile<1x1xi32> -> tile<1x1024xi32>
    %129 = cmpi less_than_or_equal %122, %128, signed : tile<1x1024xi32> -> tile<1x1024xi1>
    %130 = constant <f32: -Infinity> : tile<1x1024xf32>
    %131 = select %129, %108, %130 : tile<1x1024xi1>, tile<1x1024xf32>
    %132 = subf %131, %92 rounding<nearest_even> : tile<1x1024xf32>
    %133 = exp %132 : tile<1x1024xf32>
    %134 = divf %133, %96 rounding<nearest_even> : tile<1x1024xf32>
    %135 = constant <i32: 4> : tile<i32>
    %136 = muli %102, %135 : tile<i32>
    %137 = constant <i32: 1> : tile<i32>
    %138 = addi %136, %137 : tile<i32>
    %139 = store_view_tko weak %134, %100[%64, %138] token=%106 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %140 = constant <i32: 2> : tile<i32>
    %141, %142 = load_view_tko weak %63[%64, %140] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %143 = constant <i32: 1024> : tile<i32>
    %144 = muli %140, %143 : tile<i32>
    %145 = reshape %144 : tile<i32> -> tile<1x1xi32>
    %146 = broadcast %145 : tile<1x1xi32> -> tile<1x1024xi32>
    %147 = iota : tile<1xi32>
    %148 = reshape %147 : tile<1xi32> -> tile<1x1xi32>
    %149 = broadcast %148 : tile<1x1xi32> -> tile<1x1024xi32>
    %150 = constant <i32: 0> : tile<1x1024xi32>
    %151 = muli %149, %150 : tile<1x1024xi32>
    %152 = addi %146, %151 : tile<1x1024xi32>
    %153 = iota : tile<1024xi32>
    %154 = reshape %153 : tile<1024xi32> -> tile<1x1024xi32>
    %155 = addi %152, %154 : tile<1x1024xi32>
    %156, %157, %158 = get_tile_block_id : tile<i32>
    %159 = addi %156, %arg1 : tile<i32>
    %160 = reshape %159 : tile<i32> -> tile<1x1xi32>
    %161 = broadcast %160 : tile<1x1xi32> -> tile<1x1024xi32>
    %162 = cmpi less_than_or_equal %155, %161, signed : tile<1x1024xi32> -> tile<1x1024xi1>
    %163 = constant <f32: -Infinity> : tile<1x1024xf32>
    %164 = select %162, %141, %163 : tile<1x1024xi1>, tile<1x1024xf32>
    %165 = subf %164, %92 rounding<nearest_even> : tile<1x1024xf32>
    %166 = exp %165 : tile<1x1024xf32>
    %167 = divf %166, %96 rounding<nearest_even> : tile<1x1024xf32>
    %168 = constant <i32: 4> : tile<i32>
    %169 = muli %102, %168 : tile<i32>
    %170 = constant <i32: 2> : tile<i32>
    %171 = addi %169, %170 : tile<i32>
    %172 = store_view_tko weak %167, %100[%64, %171] token=%139 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %173 = constant <i32: 3> : tile<i32>
    %174, %175 = load_view_tko weak %63[%64, %173] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xf32>, token
    %176 = constant <i32: 1024> : tile<i32>
    %177 = muli %173, %176 : tile<i32>
    %178 = reshape %177 : tile<i32> -> tile<1x1xi32>
    %179 = broadcast %178 : tile<1x1xi32> -> tile<1x1024xi32>
    %180 = iota : tile<1xi32>
    %181 = reshape %180 : tile<1xi32> -> tile<1x1xi32>
    %182 = broadcast %181 : tile<1x1xi32> -> tile<1x1024xi32>
    %183 = constant <i32: 0> : tile<1x1024xi32>
    %184 = muli %182, %183 : tile<1x1024xi32>
    %185 = addi %179, %184 : tile<1x1024xi32>
    %186 = iota : tile<1024xi32>
    %187 = reshape %186 : tile<1024xi32> -> tile<1x1024xi32>
    %188 = addi %185, %187 : tile<1x1024xi32>
    %189, %190, %191 = get_tile_block_id : tile<i32>
    %192 = addi %189, %arg1 : tile<i32>
    %193 = reshape %192 : tile<i32> -> tile<1x1xi32>
    %194 = broadcast %193 : tile<1x1xi32> -> tile<1x1024xi32>
    %195 = cmpi less_than_or_equal %188, %194, signed : tile<1x1024xi32> -> tile<1x1024xi1>
    %196 = constant <f32: -Infinity> : tile<1x1024xf32>
    %197 = select %195, %174, %196 : tile<1x1024xi1>, tile<1x1024xf32>
    %198 = subf %197, %92 rounding<nearest_even> : tile<1x1024xf32>
    %199 = exp %198 : tile<1x1024xf32>
    %200 = divf %199, %96 rounding<nearest_even> : tile<1x1024xf32>
    %201 = constant <i32: 4> : tile<i32>
    %202 = muli %102, %201 : tile<i32>
    %203 = constant <i32: 3> : tile<i32>
    %204 = addi %202, %203 : tile<i32>
    %205 = store_view_tko weak %200, %100[%64, %204] token=%172 : tile<1x1024xf32>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<4x4096xf32, strides=[4096, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
